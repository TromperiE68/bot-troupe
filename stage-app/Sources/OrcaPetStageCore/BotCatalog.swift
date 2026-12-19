import Foundation

public enum StableHash {
    /// Deterministic 64-bit FNV-1a hash so colors, pet assignments, and slot anchors remain stable across launches.
    public static func fnv1a64(_ text: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return hash
    }
}

public enum BotIdNormalizer {
    private static let reservedEmpty: Set<String> = ["none", "null", "undefined", "__none__"]

    /// Normalizes an arbitrary bot slug or directory name into a lowercase safe identifier (`[a-z0-9_-]`).
    /// Kept identical to TypeScript `normalizeBotId` in `plugin/src/worker.ts`.
    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !reservedEmpty.contains(trimmed) else { return nil }

        var result = ""
        result.reserveCapacity(trimmed.count)
        var lastWasDash = false

        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let isLowerAlpha = (v >= 0x61 && v <= 0x7A)
            let isDigit = (v >= 0x30 && v <= 0x39)
            if isLowerAlpha || isDigit || scalar == "_" {
                result.unicodeScalars.append(scalar)
                lastWasDash = false
            } else {
                if !result.isEmpty && !lastWasDash {
                    result.append("-")
                    lastWasDash = true
                }
            }
        }

        while result.hasSuffix("-") {
            result.removeLast()
        }
        return result.isEmpty ? nil : result
    }

    /// Generates a readable fallback display name from a slug (e.g. `"code-reviewer"` -> `"Code Reviewer"`).
    public static func defaultDisplayName(for botId: String) -> String {
        let parts = botId
            .split { $0 == "-" || $0 == "_" || $0 == " " }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return botId }
        return parts.map { part in
            guard let first = part.first else { return "" }
            return String(first).uppercased() + String(part.dropFirst())
        }.joined(separator: " ")
    }
}

public struct BotRGB: Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = min(max(r, 0.0), 1.0)
        self.g = min(max(g, 0.0), 1.0)
        self.b = min(max(b, 0.0), 1.0)
    }

    public init(hex: UInt32) {
        self.r = Double((hex >> 16) & 0xFF) / 255.0
        self.g = Double((hex >> 8) & 0xFF) / 255.0
        self.b = Double(hex & 0xFF) / 255.0
    }

    public init?(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        self.init(hex: value)
    }

    public var hexString: String {
        let ri = Int((r * 255.0).rounded())
        let gi = Int((g * 255.0).rounded())
        let bi = Int((b * 255.0).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }

    public func mixed(with other: BotRGB, factor: Double) -> BotRGB {
        let f = min(max(factor, 0.0), 1.0)
        return BotRGB(
            r: r + (other.r - r) * f,
            g: g + (other.g - g) * f,
            b: b + (other.b - b) * f
        )
    }
}

public enum RetroPalette {
    /// Curated 16-bit palette with balanced warmth and contrast for pixel sprites and bubble badges.
    public static let colors: [String] = [
        "#6C9BD2", // Sky Blue
        "#D99B52", // Warm Gold
        "#DF7B95", // Coral Rose
        "#68AD7D", // Sage Green
        "#8D7AC4", // Soft Violet
        "#58A8A8", // Retro Teal
        "#DC8464", // Terracotta
        "#7E8EC9", // Periwinkle
        "#9BB865", // Olive Mint
        "#C47BB4", // Orchid
        "#5E90B5", // Steel Azure
        "#CC9D68"  // Sandstone
    ]

    public static func hex(for botId: String) -> String {
        let idx = Int(StableHash.fnv1a64(botId) % UInt64(colors.count))
        return colors[idx]
    }

    public static func rgb(for botId: String, overrideHex: String? = nil) -> BotRGB {
        if let overrideHex, let parsed = BotRGB(hexString: overrideHex) {
            return parsed
        }
        return BotRGB(hexString: hex(for: botId)) ?? BotRGB(hex: 0x6C9BD2)
    }
}

public struct BotProfile: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let accentColorHex: String
    public let petPackId: String?
    public let source: String

    public var accentColor: BotRGB {
        BotRGB(hexString: accentColorHex) ?? RetroPalette.rgb(for: id)
    }

    public init(
        id: String,
        displayName: String,
        accentColorHex: String? = nil,
        petPackId: String? = nil,
        source: String = "runtime"
    ) {
        let normalized = BotIdNormalizer.normalize(id) ?? id.lowercased()
        self.id = normalized
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = trimmedName.isEmpty ? BotIdNormalizer.defaultDisplayName(for: normalized) : trimmedName
        if let accentColorHex, BotRGB(hexString: accentColorHex) != nil {
            self.accentColorHex = accentColorHex.hasPrefix("#") ? accentColorHex.uppercased() : "#\(accentColorHex.uppercased())"
        } else {
            self.accentColorHex = RetroPalette.hex(for: normalized)
        }
        self.petPackId = petPackId
        self.source = source
    }
}

public enum StageLanguage: String, Codable, Equatable, Sendable {
    case en
    case zh

    public init(fuzzy raw: String?) {
        guard let raw else {
            self = Self.systemPreferred()
            return
        }
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty || lower == "auto" || lower == "system" {
            self = Self.systemPreferred()
        } else if lower.hasPrefix("zh") {
            self = .zh
        } else {
            self = .en
        }
    }

    public static func systemPreferred(preferredLanguages: [String] = Locale.preferredLanguages) -> StageLanguage {
        if let first = preferredLanguages.first?.lowercased(), first.hasPrefix("zh") {
            return .zh
        }
        return .en
    }
}

public struct StatusMessageBank: Codable, Equatable, Sendable {
    public var done: [String]?
    public var waiting: [String]?
    public var failed: [String]?

    public static let empty = StatusMessageBank(done: nil, waiting: nil, failed: nil)

    public init(done: [String]? = nil, waiting: [String]? = nil, failed: [String]? = nil) {
        self.done = Self.clean(done)
        self.waiting = Self.clean(waiting)
        self.failed = Self.clean(failed)
    }

    private static func clean(_ list: [String]?) -> [String]? {
        guard let list else { return nil }
        let trimmed = list
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func fromJSONObject(_ obj: [String: Any]) -> StatusMessageBank {
        StatusMessageBank(
            done: obj["done"] as? [String],
            waiting: obj["waiting"] as? [String],
            failed: obj["failed"] as? [String]
        )
    }

    public func jsonObject() -> [String: Any] {
        var dict: [String: Any] = [:]
        if let done { dict["done"] = done }
        if let waiting { dict["waiting"] = waiting }
        if let failed { dict["failed"] = failed }
        return dict
    }

    public func message(
        for kind: BubbleKind,
        botId: String,
        language: StageLanguage,
        rotationCounter: UInt64? = nil
    ) -> String {
        let defaults: [String]
        let overrides: [String]?
        switch kind {
        case .done, .tts, .chat:
            overrides = done
            defaults = language == .zh
                ? ["好了。", "处理完了。", "搞定啦。", "已经完成。", "可以看看结果了。", "这边收工啦。"]
                : ["Done.", "All set.", "Wrapped up.", "Ready for review.", "Finished up.", "Good to go."]
        case .waiting:
            overrides = waiting
            defaults = language == .zh
                ? ["等你确认。", "这边需要你看一下。", "等你下一步指示。", "暂停了，等你拍板。"]
                : ["Waiting on you.", "Need your input.", "Ready for your call.", "Paused for confirmation."]
        case .asking:
            overrides = waiting
            defaults = language == .zh
                ? ["等你回答。", "需要你拍板。", "等你确认权限。", "这边停下来等你啦。"]
                : ["Waiting for your answer.", "Need your call.", "Waiting for approval.", "Paused for your input."]
        case .interaction:
            overrides = nil
            defaults = language == .zh
                ? ["交接中。", "同步一下。"]
                : ["Handing off.", "Syncing up."]
        case .failed:
            overrides = failed
            defaults = language == .zh
                ? ["出了点问题。", "遇到一点报错。", "这边卡住了，来看看。"]
                : ["Something went wrong.", "Hit a snag.", "Ran into an error."]
        }

        let pool = (overrides?.isEmpty == false) ? overrides! : defaults
        let baseHash = StableHash.fnv1a64("\(botId)|\(kind.rawValue)")
        let idx = Int((baseHash &+ (rotationCounter ?? 0)) % UInt64(pool.count))
        return pool[idx]
    }
}

public final class BotRegistry: @unchecked Sendable {
    public static let demoFallbackProfiles: [BotProfile] = [
        BotProfile(id: "atlas", displayName: "Atlas", source: "demo"),
        BotProfile(id: "nova", displayName: "Nova", source: "demo"),
        BotProfile(id: "echo", displayName: "Echo", source: "demo")
    ]

    public static var defaultBotsDirectory: URL {
        if let env = ProcessInfo.processInfo.environment["ORCA_BOTS_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".orca/bots", isDirectory: true)
    }

    public let botsDirectory: URL
    private var discoveredById: [String: BotProfile] = [:]
    private var runtimeById: [String: BotProfile] = [:]

    public init(botsDirectory: URL = BotRegistry.defaultBotsDirectory, scanImmediately: Bool = true) {
        self.botsDirectory = botsDirectory
        if scanImmediately {
            reloadFromDisk()
        }
    }

    @discardableResult
    public func reloadFromDisk() -> [BotProfile] {
        var found: [String: BotProfile] = [:]
        var visitedRealPaths: Set<String> = []
        let fm = FileManager.default

        if let entries = try? fm.contentsOfDirectory(
            at: botsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let resolved = entry.resolvingSymlinksInPath().standardizedFileURL
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else { continue }
                guard visitedRealPaths.insert(resolved.path).inserted else { continue }
                let botJsonURL = resolved.appendingPathComponent("bot.json")
                guard fm.fileExists(atPath: botJsonURL.path) else { continue }
                guard let botId = BotIdNormalizer.normalize(entry.lastPathComponent) else { continue }

                var displayName = BotIdNormalizer.defaultDisplayName(for: botId)
                var accentColorHex: String? = nil
                if let data = try? Data(contentsOf: botJsonURL),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let rawName = obj["name"] as? String {
                        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            displayName = trimmed
                        }
                    }
                    if let rawColor = obj["avatarColor"] as? String, BotRGB(hexString: rawColor) != nil {
                        accentColorHex = rawColor
                    }
                }

                found[botId] = BotProfile(
                    id: botId,
                    displayName: displayName,
                    accentColorHex: accentColorHex,
                    source: "filesystem"
                )
            }
        }

        discoveredById = found
        return found.values.sorted { $0.id < $1.id }
    }

    @discardableResult
    public func registerRuntimeBot(id rawId: String, displayName: String? = nil) -> BotProfile? {
        guard let botId = BotIdNormalizer.normalize(rawId) else { return nil }
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if let trimmed, !trimmed.isEmpty {
            resolvedName = trimmed
        } else if let existing = discoveredById[botId] ?? runtimeById[botId] {
            resolvedName = existing.displayName
        } else {
            resolvedName = BotIdNormalizer.defaultDisplayName(for: botId)
        }

        let existingColor = discoveredById[botId]?.accentColorHex ?? runtimeById[botId]?.accentColorHex
        let source = discoveredById[botId] != nil ? "filesystem" : "runtime"
        let profile = BotProfile(id: botId, displayName: resolvedName, accentColorHex: existingColor, source: source)
        if discoveredById[botId] != nil {
            if let trimmed, !trimmed.isEmpty {
                discoveredById[botId] = profile
            }
        } else {
            runtimeById[botId] = profile
        }
        return profile
    }

    public func profile(for rawId: String, config: StageConfig = .default) -> BotProfile {
        let botId = BotIdNormalizer.normalize(rawId) ?? rawId.lowercased()
        let base = discoveredById[botId]
            ?? runtimeById[botId]
            ?? BotProfile(id: botId, displayName: BotIdNormalizer.defaultDisplayName(for: botId), source: "runtime")

        let overrideColor = config.botColors[botId]
        let overridePet = config.botPets[botId]

        return BotProfile(
            id: base.id,
            displayName: base.displayName,
            accentColorHex: overrideColor ?? base.accentColorHex,
            petPackId: overridePet ?? base.petPackId,
            source: base.source
        )
    }

    public func allKnownProfiles(config: StageConfig = .default) -> [BotProfile] {
        var ids = Set(discoveredById.keys)
        ids.formUnion(runtimeById.keys)
        ids.formUnion(config.botPets.keys)
        if let duty = config.dutyBot {
            ids.insert(duty)
        }
        return ids.sorted().map { profile(for: $0, config: config) }
    }

    public func discoveredProfiles(config: StageConfig = .default) -> [BotProfile] {
        discoveredById.keys.sorted().map { profile(for: $0, config: config) }
    }

    /// Picks 2-3 discovered real bots for the stage demo, or falls back to generic demo bots (`Atlas`, `Nova`, `Echo`).
    public func demoProfiles(config: StageConfig = .default) -> [BotProfile] {
        let real = allKnownProfiles(config: config).filter { $0.source != "demo" }
        if real.count >= 3 {
            return Array(real.prefix(3))
        }
        if real.count == 2 {
            return real
        }
        if real.count == 1 {
            let fallback = Self.demoFallbackProfiles
                .filter { $0.id != real[0].id }
                .prefix(2)
                .map { profile(for: $0.id, config: config) }
            return [real[0]] + fallback
        }
        return Self.demoFallbackProfiles.map { base in
            BotProfile(
                id: base.id,
                displayName: base.displayName,
                accentColorHex: config.botColors[base.id] ?? base.accentColorHex,
                petPackId: config.botPets[base.id],
                source: "demo"
            )
        }
    }
}
