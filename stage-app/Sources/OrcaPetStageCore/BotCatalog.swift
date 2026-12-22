import Darwin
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

    /// Normalizes a raw Orca bot identifier (`"alpha"` or `"orca:alpha"`) into a canonical bare slug.
    /// Rejects non-`orca:` colons, nested colons (`"orca:a:b"`), path separators, traversal sequences, and control chars.
    public static func canonicalOrcaBotSlug(from raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        if trimmed.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix) {
            let rest = String(trimmed.dropFirst(HarnessIdNormalizer.orcaEntityPrefix.count))
            guard !rest.isEmpty, !rest.contains(":") else { return nil }
            return normalize(rest)
        }
        guard !trimmed.contains(":") else { return nil }
        return normalize(trimmed)
    }

    /// Normalizes a cross-bot interaction endpoint (`"orca:sakiko"`, `"sakiko"`, `"codex"`).
    /// Preserves valid `"orca:<slug>"` namespace prefixes instead of flattening `:` into `-`.
    public static func normalizeInteractionEndpoint(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix) {
            guard let slug = canonicalOrcaBotSlug(from: trimmed) else { return nil }
            return "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        }
        return normalize(trimmed)
    }

    /// Returns `true` when two normalized interaction endpoints refer to the exact same participant
    /// (including `"orca:sakiko"` vs bare `"sakiko"`).
    public static func areEquivalentInteractionEndpoints(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let lhsIsOrca = lhs.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix)
        let rhsIsOrca = rhs.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix)
        guard lhsIsOrca != rhsIsOrca else { return false }
        let bare = lhsIsOrca ? rhs : lhs
        guard !HarnessIdNormalizer.isHarnessOrAlias(bare) else { return false }
        return canonicalOrcaBotSlug(from: lhs) == canonicalOrcaBotSlug(from: rhs)
    }

    /// True for group workspace identifiers that must never be treated as individual Orca bots.
    public static func isGroupBotSlug(_ slug: String) -> Bool {
        slug.lowercased().hasPrefix("group-")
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
        var cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard cleaned.count == 6,
              cleaned.unicodeScalars.allSatisfy({
                  let v = $0.value
                  return (v >= 0x30 && v <= 0x39)
                      || (v >= 0x41 && v <= 0x46)
                      || (v >= 0x61 && v <= 0x66)
              }),
              let value = UInt32(cleaned, radix: 16) else {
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

    /// True for transient guide/demo companions that must never be persisted to disk or runtime registries.
    public var isEphemeral: Bool {
        source == "guide" || source == "demo"
    }

    public var shouldPersist: Bool {
        !isEphemeral && BotRegistry.isPersistable(botId: id)
    }

    public init(
        id: String,
        displayName: String,
        accentColorHex: String? = nil,
        petPackId: String? = nil,
        source: String = "runtime"
    ) {
        let normalized: String
        if let orcaSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: id) {
            normalized = "\(HarnessIdNormalizer.orcaEntityPrefix)\(orcaSlug)"
        } else {
            normalized = BotIdNormalizer.normalize(id) ?? id.lowercased()
        }
        self.id = normalized
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: normalized) ?? normalized
        self.displayName = trimmedName.isEmpty ? BotIdNormalizer.defaultDisplayName(for: fallbackSlug) : trimmedName
        if let accentColorHex, let rgb = BotRGB(hexString: accentColorHex) {
            self.accentColorHex = rgb.hexString
        } else {
            self.accentColorHex = RetroPalette.hex(for: normalized)
        }
        self.petPackId = petPackId
        self.source = source
    }
}

// MARK: - Harness Identity, Alias Normalization & Original Palette Defaults

/// Canonicalizes harness identifiers and legacy aliases (including `claude`, `dsh`, `gemini`)
/// while keeping namespaced Orca bots (`orca:<slug>`) strictly isolated.
public enum HarnessIdNormalizer {
    public static let orcaEntityPrefix = "orca:"

    private static let aliasTable: [String: HarnessID] = [
        "claude-code": .claudeCode,
        "claude": .claudeCode,
        "claude_code": .claudeCode,
        "claudecode": .claudeCode,
        "codex": .codex,
        "codex-cli": .codex,
        "codex_cli": .codex,
        "deepseek-harness": .deepseekHarness,
        "dsh": .deepseekHarness,
        "deepseek_harness": .deepseekHarness,
        "deepseekharness": .deepseekHarness,
        "antigravity": .antigravity,
        "cursor": .cursor,
        "cursor-cli": .cursor,
        "cursor_cli": .cursor,
        "gemini-cli": .geminiCLI,
        "gemini": .geminiCLI,
        "gemini_cli": .geminiCLI,
        "geminicli": .geminiCLI,
        "opencode": .openCode,
        "open-code": .openCode,
        "open_code": .openCode,
        "orca": .orca,
        "orca-plugin": .orca,
        "orca_plugin": .orca,
        "paseo": .paseo,
        "external": .external
    ]

    /// Extracts `<slug>` from an `"orca:<slug>"` namespaced Orca bot identifier.
    /// Returns `nil` for plain IDs or invalid slugs.
    public static func orcaNamedBotSlug(from raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix(orcaEntityPrefix) else { return nil }
        let rest = String(trimmed.dropFirst(orcaEntityPrefix.count))
        return BotIdNormalizer.normalize(rest)
    }

    /// Normalizes a harness identifier or legacy alias into a canonical `HarnessID`.
    /// Namespaced Orca bots (`"orca:<slug>"`) return `nil` so they are never collapsed into a harness.
    public static func normalize(_ raw: String?) -> HarnessID? {
        guard let raw else { return nil }
        if orcaNamedBotSlug(from: raw) != nil {
            return nil
        }
        guard let slug = BotIdNormalizer.normalize(raw) else { return nil }
        if let mapped = aliasTable[slug] {
            return mapped
        }
        let compact = slug.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
        return aliasTable[compact]
    }

    /// Normalizes to a canonical `HarnessID`, routing unknown identifiers into the isolated `.external` namespace.
    public static func normalizeOrExternal(_ raw: String?) -> HarnessID {
        normalize(raw) ?? .external
    }

    public static func isHarnessOrAlias(_ raw: String?) -> Bool {
        normalize(raw) != nil
    }

    /// Returns all recognized lowercase aliases for `harness`, canonical raw value first.
    public static func aliases(for harness: HarnessID) -> [String] {
        var out: [String] = [harness.rawValue]
        if let key = harness.integrationKey, !out.contains(key) {
            out.append(key)
        }
        for (alias, target) in aliasTable.sorted(by: { $0.key < $1.key }) where target == harness {
            if !out.contains(alias) {
                out.append(alias)
            }
        }
        return out
    }

    /// Default dark pixel outline hex derived neutrally (overridden by valid in-pack `metadata.outlineColor`).
    public static func defaultOutlineHex(for harness: HarnessID) -> String {
        let base = BotRGB(hexString: harness.defaultAccentColorHex) ?? BotRGB(hex: 0x6C9BD2)
        return base.mixed(with: BotRGB(hex: 0x161420), factor: 0.78).hexString
    }

    /// Secondary trim hex derived from the canonical `StageContracts` harness accent color.
    public static func defaultTrimHex(for harness: HarnessID) -> String {
        let base = BotRGB(hexString: harness.defaultAccentColorHex) ?? BotRGB(hex: 0x6C9BD2)
        return base.mixed(with: BotRGB(hex: 0xFFF7E0), factor: 0.50).hexString
    }
}

// MARK: - Concurrent Session Badge Spec & Bubble Basename Sanitization

/// Pure Core model for the minimal pixel `×N` concurrent-session corner badge (shown strictly when `count >= 2`).
public struct SessionBadgeSpec: Equatable, Sendable {
    public static let maxDisplayCount: Int = 99

    public let count: Int
    public let label: String
    public let isAmber: Bool

    public init(count: Int, label: String, isAmber: Bool) {
        self.count = count
        self.label = label
        self.isAmber = isAmber
    }

    public static func shouldShow(count: Int) -> Bool {
        SessionAggregationPolicy.shouldShowBadge(count: count)
    }

    public static func label(for count: Int) -> String? {
        guard shouldShow(count: count) else { return nil }
        return count > maxDisplayCount ? "×\(maxDisplayCount)+" : "×\(count)"
    }

    public static func from(count: Int, hasAsking: Bool = false) -> SessionBadgeSpec? {
        guard let label = label(for: count) else { return nil }
        return SessionBadgeSpec(count: count, label: label, isAmber: hasAsking)
    }

    public static func from(snapshot: HarnessSnapshot) -> SessionBadgeSpec? {
        guard snapshot.shouldShowBadge else { return nil }
        return from(count: snapshot.badgeCount, hasAsking: snapshot.urgency == .asking)
    }

    public static func from(snapshot: NamedBotSnapshot) -> SessionBadgeSpec? {
        from(count: snapshot.badgeCount, hasAsking: snapshot.urgency == .asking)
    }
}

/// Sanitizes bubble display text and session directory basenames so full filesystem paths,
/// control characters, and bidirectional override characters are never rendered.
public enum BubbleTextSanitizer {
    public static let maxBasenameLength: Int = StageProtocol.maxBasenameLength
    public static let maxBubbleBasenameDisplayLength: Int = 24
    public static let maxBubbleBodyDisplayLength: Int = 240

    private static func isUnsafeScalar(_ scalar: Unicode.Scalar, allowNewline: Bool) -> Bool {
        let v = scalar.value
        if allowNewline && (v == 0x0A || v == 0x0D) {
            return false
        }
        if v < 0x20 || (v >= 0x7F && v <= 0x9F) {
            return true
        }
        // Strip zero-width & Unicode bidi override / isolate controls.
        if (v >= 0x200B && v <= 0x200F)
            || (v >= 0x202A && v <= 0x202E)
            || (v >= 0x2066 && v <= 0x2069)
            || v == 0xFEFF {
            return true
        }
        return false
    }

    /// Strict basename sanitizer matching `Event.isSafeBasename`.
    /// Rejects any path separator (`/`, `\`), drive colon (`:`), tilde prefix (`~`), `.`, `..`,
    /// control characters, or bidi overrides. Truncates cleanly with `…` when longer than `maxLength`.
    public static func sanitizeBasename(
        _ raw: String?,
        maxLength: Int = maxBasenameLength
    ) -> String? {
        guard let raw, maxLength >= 2 else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.hasPrefix("~"),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(":") else {
            return nil
        }

        if trimmed.unicodeScalars.contains(where: { isUnsafeScalar($0, allowNewline: false) }) {
            return nil
        }

        let collapsed = trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty, collapsed != ".", collapsed != ".." else {
            return nil
        }

        if collapsed.count <= maxLength {
            return collapsed
        }
        let prefix = String(collapsed.prefix(maxLength - 1))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? nil : (prefix + "…")
    }

    /// Sanitizes free bubble body text while preserving explicit newlines.
    /// Redacts accidental absolute home-directory paths (`/Users/...`, `/home/...`, `C:\Users\...`).
    public static func sanitizeDisplayText(
        _ raw: String?,
        maxLength: Int = maxBubbleBodyDisplayLength,
        preserveNewlines: Bool = true
    ) -> String {
        guard let raw, maxLength > 0 else { return "" }
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: preserveNewlines ? "\n" : " ")
        var cleanedScalars = String.UnicodeScalarView()
        cleanedScalars.reserveCapacity(min(normalized.count, maxLength * 2))
        for scalar in normalized.unicodeScalars {
            if isUnsafeScalar(scalar, allowNewline: preserveNewlines) {
                continue
            }
            if !preserveNewlines && (scalar.value == 0x0A || scalar.value == 0x0D) {
                cleanedScalars.append(" ")
            } else {
                cleanedScalars.append(scalar)
            }
        }
        var text = String(cleanedScalars)
        text = redactAbsoluteHomePaths(in: text)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > maxLength {
            if maxLength == 1 {
                return "…"
            }
            let prefix = String(text.prefix(maxLength - 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return prefix.isEmpty ? "…" : (prefix + "…")
        }
        return text
    }

    private static let homePathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:/Users/[^\s"'<>|]+|/home/[^\s"'<>|]+|[A-Za-z]:\\Users\\[^\s"'<>|]+)"#
    )

    private static func redactAbsoluteHomePaths(in text: String) -> String {
        guard let regex = homePathRegex else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = text
        for match in matches.reversed() {
            guard let swiftRange = Range(match.range, in: out) else { continue }
            let fragment = String(out[swiftRange])
            let replacement: String
            if fragment.contains("\\") {
                replacement = "~"
            } else {
                replacement = PathRedactor.redact(fragment)
            }
            out.replaceSubrange(swiftRange, with: replacement)
        }
        return out
    }

    /// Selects the highest-priority session from a snapshot list using `SessionAggregationPolicy`
    /// and returns its strictly sanitized compact directory basename (or `nil` if unavailable/unsafe).
    public static func pickWinningBasename(
        from sessions: [SessionSnapshot],
        maxLength: Int = maxBubbleBasenameDisplayLength
    ) -> String? {
        guard !sessions.isEmpty else { return nil }
        var best: SessionSnapshot?
        for session in sessions {
            guard let current = best else {
                best = session
                continue
            }
            let lhs = SessionAggregationPolicy.ArbitrationKey(
                urgency: session.urgency,
                occurredAtMs: session.occurredAtMs,
                eventId: session.lastEventId,
                sessionKey: session.key
            )
            let rhs = SessionAggregationPolicy.ArbitrationKey(
                urgency: current.urgency,
                occurredAtMs: current.occurredAtMs,
                eventId: current.lastEventId,
                sessionKey: current.key
            )
            if SessionAggregationPolicy.isHigherPriority(lhs, than: rhs) {
                best = session
            }
        }
        return sanitizeBasename(best?.cwdBasename, maxLength: maxLength)
    }

    public static func pickWinningBasename(
        from snapshot: HarnessSnapshot,
        maxLength: Int = maxBubbleBasenameDisplayLength
    ) -> String? {
        if let direct = pickWinningBasename(from: snapshot.sessions, maxLength: maxLength) {
            return direct
        }
        let nested = snapshot.namedBots.flatMap(\.sessions)
        return pickWinningBasename(from: nested, maxLength: maxLength)
    }

    public static func pickWinningBasename(
        from snapshot: NamedBotSnapshot,
        maxLength: Int = maxBubbleBasenameDisplayLength
    ) -> String? {
        pickWinningBasename(from: snapshot.sessions, maxLength: maxLength)
    }
}

// MARK: - StageConfig Harness Skin & Reversible Proxy Bot Helpers

public extension StageConfig {
    /// Storage key inside `StageConfig.unknownFields` for reversible harness proxy bot bindings
    /// until `ConfigStore` promotes it to a first-class v2 schema property.
    static let proxyBotsStorageKey = "proxyBots"

    /// Reversible mapping from canonical `HarnessID` to an Orca named bot slug used strictly for visual presentation.
    var proxyBots: [HarnessID: String] {
        guard case let .object(rawMap)? = unknownFields[Self.proxyBotsStorageKey] else {
            return [:]
        }
        var result: [HarnessID: String] = [:]
        for (rawKey, rawValue) in rawMap {
            guard let harness = HarnessIdNormalizer.normalize(rawKey),
                  harness.isFirstClass,
                  case let .string(rawTarget) = rawValue,
                  let normalizedTarget = Self.sanitizeProxyTarget(rawTarget) else {
                continue
            }
            result[harness] = normalizedTarget
        }
        return result
    }

    func proxyBot(for harness: HarnessID) -> String? {
        proxyBots[harness]
    }

    /// Returns a copy with a reversible proxy bot assignment for `harness`.
    /// Passing `nil`, empty string, or any harness ID/alias clears the proxy cleanly.
    func settingProxyBot(for harness: HarnessID, to rawBotId: String?) -> StageConfig {
        guard harness.isFirstClass else { return self }
        var next = self
        var map: [String: JSONValue] = [:]
        if case let .object(existing)? = next.unknownFields[Self.proxyBotsStorageKey] {
            map = existing
        }
        for alias in HarnessIdNormalizer.aliases(for: harness) {
            map.removeValue(forKey: alias)
        }
        if let sanitized = Self.sanitizeProxyTarget(rawBotId) {
            map[harness.rawValue] = .string(sanitized)
        }
        if map.isEmpty {
            next.unknownFields.removeValue(forKey: Self.proxyBotsStorageKey)
        } else {
            next.unknownFields[Self.proxyBotsStorageKey] = .object(map)
        }
        return next
    }

    /// Reads an explicit user-selected skin for `harness`, checking canonical raw value before legacy aliases.
    func selectedHarnessPet(for harness: HarnessID) -> String? {
        for key in HarnessIdNormalizer.aliases(for: harness) {
            if let value = botPets[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    /// Returns the lowercased `<asset-id>` when `harness` explicitly selects a preinstalled model skin (`model:<asset-id>`).
    func selectedHarnessModelAssetId(for harness: HarnessID) -> String? {
        guard let selected = selectedHarnessPet(for: harness) else { return nil }
        let lower = selected.lowercased()
        let prefix = "model:"
        guard lower.hasPrefix(prefix) else { return nil }
        let assetId = String(lower.dropFirst(prefix.count))
        return assetId.isEmpty ? nil : assetId
    }

    /// Returns a copy with `harness`'s explicit skin updated under its canonical key (clearing legacy alias duplicates).
    /// Passing `nil` or empty string restores automatic resolution (proxy > preinstalled > procedural).
    func settingHarnessPet(for harness: HarnessID, to rawPackId: String?) -> StageConfig {
        var next = self
        for alias in HarnessIdNormalizer.aliases(for: harness) {
            next.botPets.removeValue(forKey: alias)
        }
        if let trimmed = rawPackId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            next.botPets[harness.rawValue] = trimmed
        }
        return next
    }

    /// Reads an explicit user-configured accent color override for `harness`, checking canonical key then legacy aliases.
    func selectedHarnessColor(for harness: HarnessID) -> String? {
        for key in HarnessIdNormalizer.aliases(for: harness) {
            if let raw = botColors[key], let rgb = BotRGB(hexString: raw) {
                return rgb.hexString
            }
        }
        return nil
    }

    /// Reads an explicit user-selected skin for an Orca named bot (`"orca:<slug>"` first).
    /// Falls back to a legacy bare `<slug>` key ONLY when `<slug>` does not collide with any harness ID/alias.
    func selectedOrcaBotPet(for rawBotId: String) -> String? {
        guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: rawBotId),
              BotRegistry.isPersistable(botId: slug),
              !BotIdNormalizer.isGroupBotSlug(slug) else {
            return nil
        }
        let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        if let namespaced = botPets[entityId]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !namespaced.isEmpty {
            return namespaced
        }
        if !HarnessIdNormalizer.isHarnessOrAlias(slug),
           let legacy = botPets[slug]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty {
            return legacy
        }
        return nil
    }

    /// Returns a copy with an Orca named bot's explicit skin saved strictly under `"orca:<slug>"`.
    /// Removes a stale legacy bare `<slug>` key ONLY when `<slug>` does not collide with any harness ID/alias.
    /// Passing `nil`, empty string, or whitespace clears the explicit binding cleanly without touching any other bot or harness.
    func settingOrcaBotPet(for rawBotId: String, to rawPackId: String?) -> StageConfig {
        guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: rawBotId),
              BotRegistry.isPersistable(botId: slug),
              !BotIdNormalizer.isGroupBotSlug(slug) else {
            return self
        }
        var next = self
        let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        if !HarnessIdNormalizer.isHarnessOrAlias(slug) {
            next.botPets.removeValue(forKey: slug)
        }
        if let trimmed = rawPackId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            next.botPets[entityId] = trimmed
        } else {
            next.botPets.removeValue(forKey: entityId)
        }
        return next
    }

    /// Reads an explicit user-configured accent color override for an Orca named bot (`"orca:<slug>"` first).
    /// Falls back to a legacy bare `<slug>` key ONLY when `<slug>` does not collide with any harness ID/alias.
    func selectedOrcaBotColor(for rawBotId: String) -> String? {
        guard let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: rawBotId),
              BotRegistry.isPersistable(botId: slug),
              !BotIdNormalizer.isGroupBotSlug(slug) else {
            return nil
        }
        let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        if let raw = botColors[entityId], let rgb = BotRGB(hexString: raw) {
            return rgb.hexString
        }
        if !HarnessIdNormalizer.isHarnessOrAlias(slug),
           let raw = botColors[slug],
           let rgb = BotRGB(hexString: raw) {
            return rgb.hexString
        }
        return nil
    }

    private static func sanitizeProxyTarget(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = HarnessIdNormalizer.orcaNamedBotSlug(from: raw) ?? raw
        guard let normalized = BotIdNormalizer.normalize(stripped),
              BotRegistry.isPersistable(botId: normalized),
              !HarnessIdNormalizer.isHarnessOrAlias(normalized) else {
            return nil
        }
        return normalized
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
    public static let onboardingGuideProfileId = "stage-guide"
    private static let maxBotManifestBytes: Int = 262_144 // 256 KiB

    private struct DirectoryIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    public static let demoFallbackProfiles: [BotProfile] = [
        BotProfile(id: "atlas", displayName: "Atlas", source: "demo"),
        BotProfile(id: "nova", displayName: "Nova", source: "demo"),
        BotProfile(id: "echo", displayName: "Echo", source: "demo")
    ]

    public static func isPersistable(botId rawId: String) -> Bool {
        guard let normalized = BotIdNormalizer.canonicalOrcaBotSlug(from: rawId) else { return false }
        return normalized != onboardingGuideProfileId
    }

    /// Transient onboarding guide pet shown before any harness connects; never persisted or registered.
    public static func onboardingGuideProfile(
        language: StageLanguage = .en,
        config: StageConfig = .default
    ) -> BotProfile {
        BotProfile(
            id: onboardingGuideProfileId,
            displayName: language == .zh ? "桌宠向导" : "Pet Guide",
            accentColorHex: HarnessID.orca.defaultAccentColorHex,
            petPackId: nil,
            source: "guide"
        )
    }

    public static func onboardingGuideMessage(language: StageLanguage) -> String {
        language == .zh ? "把我接到你的 AI 上吧。" : "Connect me to your AI tool."
    }

    public static var defaultBotsDirectory: URL {
        if let env = ProcessInfo.processInfo.environment["ORCA_BOTS_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".orca/bots", isDirectory: true)
    }

    public let botsDirectory: URL
    private let expectedUID: uid_t
    private var discoveredById: [String: BotProfile] = [:]
    private var runtimeById: [String: BotProfile] = [:]

    public init(botsDirectory: URL = BotRegistry.defaultBotsDirectory, scanImmediately: Bool = true) {
        self.botsDirectory = botsDirectory
        self.expectedUID = getuid()
        if scanImmediately {
            reloadFromDisk()
        }
    }

    init(botsDirectory: URL, expectedUID: uid_t, scanImmediately: Bool = true) {
        self.botsDirectory = botsDirectory
        self.expectedUID = expectedUID
        if scanImmediately {
            reloadFromDisk()
        }
    }

    /// Scans `botsDirectory` strictly for individual Orca bot directories containing a regular `bot.json`.
    /// Enforces the same trusted-file boundaries as `PetAssetLoader` and `ConfigStore`:
    /// `O_NOFOLLOW`, owner `expectedUID`, no group/other write bits (`(st_mode & 0o022) == 0`, so standard
    /// `0755`/`0644` and private `0700`/`0600` installs work without changing permissions), single hardlink
    /// (`st_nlink == 1`), and bounded size (`<= 256 KiB`).
    /// Reads only minimal public roster metadata (`name`, optional valid `#RRGGBB` `avatarColor`);
    /// never reads `agent`, `members`, chat history, or session data.
    @discardableResult
    public func reloadFromDisk() -> [BotProfile] {
        var found: [String: BotProfile] = [:]
        var visitedDirs: Set<DirectoryIdentity> = []

        let rootFD = open(botsDirectory.standardizedFileURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            discoveredById = [:]
            return []
        }
        defer { close(rootFD) }

        var rootSt = stat()
        guard fstat(rootFD, &rootSt) == 0,
              (rootSt.st_mode & S_IFMT) == S_IFDIR,
              rootSt.st_uid == expectedUID,
              (rootSt.st_mode & 0o022) == 0 else {
            discoveredById = [:]
            return []
        }

        let dupFD = dup(rootFD)
        guard dupFD >= 0, let handle = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            discoveredById = [:]
            return []
        }
        defer { closedir(handle) }

        var entryNames: [String] = []
        while let entryPtr = readdir(handle) {
            var entry = entryPtr.pointee
            let name = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            guard !name.isEmpty,
                  !name.hasPrefix("."),
                  !name.contains(":"),
                  !name.contains("/"),
                  !name.contains("\\"),
                  !name.contains(".."),
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                continue
            }
            entryNames.append(name)
        }

        for name in entryNames.sorted() {
            guard let botId = BotIdNormalizer.canonicalOrcaBotSlug(from: name),
                  Self.isPersistable(botId: botId),
                  !BotIdNormalizer.isGroupBotSlug(botId) else {
                continue
            }

            let botDirFD = name.withCString { cName in
                openat(rootFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard botDirFD >= 0 else { continue }
            defer { close(botDirFD) }

            var dirSt = stat()
            guard fstat(botDirFD, &dirSt) == 0,
                  (dirSt.st_mode & S_IFMT) == S_IFDIR,
                  dirSt.st_uid == expectedUID,
                  (dirSt.st_mode & 0o022) == 0 else {
                continue
            }

            let dirIdentity = DirectoryIdentity(device: UInt64(dirSt.st_dev), inode: UInt64(dirSt.st_ino))
            guard visitedDirs.insert(dirIdentity).inserted else { continue }

            let jsonFD = openat(botDirFD, "bot.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard jsonFD >= 0 else { continue }
            defer { close(jsonFD) }

            var jsonSt = stat()
            guard fstat(jsonFD, &jsonSt) == 0,
                  (jsonSt.st_mode & S_IFMT) == S_IFREG,
                  jsonSt.st_uid == expectedUID,
                  jsonSt.st_nlink == 1,
                  (jsonSt.st_mode & 0o022) == 0,
                  jsonSt.st_size >= 0,
                  jsonSt.st_size <= off_t(Self.maxBotManifestBytes) else {
                continue
            }

            guard let data = Self.readBoundedData(fd: jsonFD, maxBytes: Self.maxBotManifestBytes) else {
                continue
            }

            var displayName = BotIdNormalizer.defaultDisplayName(for: botId)
            var accentColorHex: String? = nil
            if !HookJSONInspector.exceedsMaxDepth(data, maxDepth: StageRouteValidator.maxJSONDepth),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let rawName = obj["name"] as? String,
                   let sanitized = BasenameSanitizer.sanitizeDisplayName(rawName, maxLength: StageProtocol.maxDisplayNameLength) {
                    displayName = sanitized
                }
                if let rawColor = obj["avatarColor"] as? String,
                   let validRGB = BotRGB(hexString: rawColor) {
                    accentColorHex = validRGB.hexString
                }
            }

            // Preserve first deterministic entry if two raw folder names normalize to the same slug.
            if found[botId] == nil {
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

    private static func readBoundedData(fd: Int32, maxBytes: Int) -> Data? {
        let chunkSize = 16 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var result = Data()
        while true {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return read(fd, base, chunkSize)
            }
            if n > 0 {
                guard result.count + n <= maxBytes else { return nil }
                result.append(contentsOf: buffer[0..<n])
            } else if n == 0 {
                return result
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
    }

    @discardableResult
    public func registerRuntimeBot(id rawId: String, displayName: String? = nil) -> BotProfile? {
        let sanitizedName = displayName.flatMap {
            BasenameSanitizer.sanitizeDisplayName($0, maxLength: StageProtocol.maxDisplayNameLength)
        }
        if let orcaSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: rawId) {
            guard BotIdNormalizer.canonicalOrcaBotSlug(from: rawId) == orcaSlug,
                  Self.isPersistable(botId: orcaSlug),
                  !BotIdNormalizer.isGroupBotSlug(orcaSlug) else {
                return nil
            }
            let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(orcaSlug)"
            let resolvedName = sanitizedName
                ?? discoveredById[orcaSlug]?.displayName
                ?? runtimeById[entityId]?.displayName
                ?? BotIdNormalizer.defaultDisplayName(for: orcaSlug)
            let existingColor = discoveredById[orcaSlug]?.accentColorHex ?? runtimeById[entityId]?.accentColorHex
            let profile = BotProfile(id: entityId, displayName: resolvedName, accentColorHex: existingColor, source: "orca-named")
            runtimeById[entityId] = profile
            return profile
        }

        guard let botId = BotIdNormalizer.canonicalOrcaBotSlug(from: rawId),
              Self.isPersistable(botId: botId),
              !BotIdNormalizer.isGroupBotSlug(botId) else {
            return nil
        }
        let resolvedName = sanitizedName
            ?? discoveredById[botId]?.displayName
            ?? runtimeById[botId]?.displayName
            ?? BotIdNormalizer.defaultDisplayName(for: botId)

        let existingColor = discoveredById[botId]?.accentColorHex ?? runtimeById[botId]?.accentColorHex
        let source = discoveredById[botId] != nil ? "filesystem" : "runtime"
        let profile = BotProfile(id: botId, displayName: resolvedName, accentColorHex: existingColor, source: source)
        if discoveredById[botId] != nil {
            if sanitizedName != nil {
                discoveredById[botId] = profile
            }
        } else {
            runtimeById[botId] = profile
        }
        return profile
    }

    /// Returns the canonical profile for any first-class harness (pre-skinning works before first event arrival).
    /// Color priority: explicit user override -> valid in-pack accent color -> `HarnessID.defaultAccentColorHex`.
    public func harnessProfile(
        for harness: HarnessID,
        config: StageConfig = .default,
        packAccentColorHex: String? = nil
    ) -> BotProfile {
        let validPackAccent = packAccentColorHex.flatMap { BotRGB(hexString: $0)?.hexString }
        let resolvedColor = config.selectedHarnessColor(for: harness)
            ?? validPackAccent
            ?? harness.defaultAccentColorHex
        let selectedPet = config.selectedHarnessPet(for: harness)
        return BotProfile(
            id: harness.rawValue,
            displayName: harness.displayName,
            accentColorHex: resolvedColor,
            petPackId: selectedPet,
            source: "harness"
        )
    }

    public func sevenToolProfiles(
        config: StageConfig = .default,
        packAccentColors: [HarnessID: String] = [:]
    ) -> [BotProfile] {
        HarnessID.sevenTools.map { harness in
            harnessProfile(for: harness, config: config, packAccentColorHex: packAccentColors[harness])
        }
    }

    public func allHarnessProfiles(
        config: StageConfig = .default,
        packAccentColors: [HarnessID: String] = [:]
    ) -> [BotProfile] {
        HarnessID.firstClassHarnesses.map { harness in
            harnessProfile(for: harness, config: config, packAccentColorHex: packAccentColors[harness])
        }
    }

    /// Lists Orca named bot profiles (preserving legacy flat IDs and `orca:<slug>` entries) without mixing in harnesses, groups, or guide pets.
    public func orcaNamedBotProfiles(config: StageConfig = .default) -> [BotProfile] {
        var slugs: Set<String> = []
        for id in discoveredById.keys
            where Self.isPersistable(botId: id)
                && !BotIdNormalizer.isGroupBotSlug(id)
                && !HarnessIdNormalizer.isHarnessOrAlias(id) {
            slugs.insert(id)
        }
        for key in runtimeById.keys {
            if let orcaSlug = BotIdNormalizer.canonicalOrcaBotSlug(from: key),
               key.lowercased().hasPrefix(HarnessIdNormalizer.orcaEntityPrefix),
               Self.isPersistable(botId: orcaSlug),
               !BotIdNormalizer.isGroupBotSlug(orcaSlug) {
                slugs.insert(orcaSlug)
            } else if let flatSlug = BotIdNormalizer.canonicalOrcaBotSlug(from: key),
                      Self.isPersistable(botId: flatSlug),
                      !BotIdNormalizer.isGroupBotSlug(flatSlug),
                      !HarnessIdNormalizer.isHarnessOrAlias(flatSlug) {
                slugs.insert(flatSlug)
            }
        }
        for key in config.botPets.keys {
            if let orcaSlug = BotIdNormalizer.canonicalOrcaBotSlug(from: key),
               key.lowercased().hasPrefix(HarnessIdNormalizer.orcaEntityPrefix),
               Self.isPersistable(botId: orcaSlug),
               !BotIdNormalizer.isGroupBotSlug(orcaSlug) {
                slugs.insert(orcaSlug)
            } else if let flatSlug = BotIdNormalizer.canonicalOrcaBotSlug(from: key),
                      Self.isPersistable(botId: flatSlug),
                      !BotIdNormalizer.isGroupBotSlug(flatSlug),
                      !HarnessIdNormalizer.isHarnessOrAlias(flatSlug) {
                slugs.insert(flatSlug)
            }
        }
        if let duty = config.dutyBot,
           let dutySlug = BotIdNormalizer.canonicalOrcaBotSlug(from: duty),
           Self.isPersistable(botId: dutySlug),
           !BotIdNormalizer.isGroupBotSlug(dutySlug),
           (duty.lowercased().hasPrefix(HarnessIdNormalizer.orcaEntityPrefix) || !HarnessIdNormalizer.isHarnessOrAlias(dutySlug)) {
            slugs.insert(dutySlug)
        }
        return slugs.sorted().map { slug in
            let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
            let legacyFlatAllowed = !HarnessIdNormalizer.isHarnessOrAlias(slug)
            let base = discoveredById[slug]
                ?? runtimeById[entityId]
                ?? (legacyFlatAllowed ? runtimeById[slug] : nil)
                ?? BotProfile(id: entityId, displayName: BotIdNormalizer.defaultDisplayName(for: slug), source: "orca-named")
            let overrideColor = config.selectedOrcaBotColor(for: entityId)
            let overridePet = config.selectedOrcaBotPet(for: entityId)
            let resolvedSource: String
            if discoveredById[slug] != nil {
                resolvedSource = "filesystem"
            } else if runtimeById[entityId] != nil || (legacyFlatAllowed && runtimeById[slug] != nil) {
                resolvedSource = "orca-named"
            } else {
                resolvedSource = "config"
            }
            return BotProfile(
                id: entityId,
                displayName: base.displayName,
                accentColorHex: overrideColor ?? base.accentColorHex,
                petPackId: overridePet ?? base.petPackId,
                source: resolvedSource
            )
        }
    }

    public func profile(for rawId: String, config: StageConfig = .default) -> BotProfile {
        if let orcaSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: rawId) {
            let entityId = "\(HarnessIdNormalizer.orcaEntityPrefix)\(orcaSlug)"
            let legacyFlatAllowed = !HarnessIdNormalizer.isHarnessOrAlias(orcaSlug)
            let base = discoveredById[orcaSlug]
                ?? runtimeById[entityId]
                ?? (legacyFlatAllowed ? runtimeById[orcaSlug] : nil)
                ?? BotProfile(id: entityId, displayName: BotIdNormalizer.defaultDisplayName(for: orcaSlug), source: "orca-named")
            let overrideColor = config.selectedOrcaBotColor(for: entityId)
            let overridePet = config.selectedOrcaBotPet(for: entityId)
            return BotProfile(
                id: entityId,
                displayName: base.displayName,
                accentColorHex: overrideColor ?? base.accentColorHex,
                petPackId: overridePet ?? base.petPackId,
                source: base.source == "filesystem" ? "filesystem" : "orca-named"
            )
        }

        let botId = BotIdNormalizer.normalize(rawId) ?? rawId.lowercased()
        if botId == Self.onboardingGuideProfileId {
            return Self.onboardingGuideProfile(language: config.language, config: config)
        }

        if let harness = HarnessIdNormalizer.normalize(botId), harness.isFirstClass {
            return harnessProfile(for: harness, config: config)
        }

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
        ids = ids.filter { Self.isPersistable(botId: $0) }
        // Deduplicate non-harness bare slugs against canonical `"orca:<slug>"` entries (prefer `"orca:<slug>"`).
        var canonicalOrcaSlugs: Set<String> = []
        for rawId in ids {
            if let orcaSlug = HarnessIdNormalizer.orcaNamedBotSlug(from: rawId),
               !HarnessIdNormalizer.isHarnessOrAlias(orcaSlug) {
                canonicalOrcaSlugs.insert(orcaSlug)
            }
        }
        var byCanonicalId: [String: BotProfile] = [:]
        for rawId in ids.sorted() {
            if HarnessIdNormalizer.orcaNamedBotSlug(from: rawId) == nil,
               let flatSlug = BotIdNormalizer.canonicalOrcaBotSlug(from: rawId),
               canonicalOrcaSlugs.contains(flatSlug) {
                continue
            }
            let resolved = profile(for: rawId, config: config)
            guard resolved.shouldPersist else { continue }
            if byCanonicalId[resolved.id] == nil {
                byCanonicalId[resolved.id] = resolved
            }
        }
        return byCanonicalId.keys.sorted().compactMap { byCanonicalId[$0] }
    }

    public func discoveredProfiles(config: StageConfig = .default) -> [BotProfile] {
        discoveredById.keys.filter { Self.isPersistable(botId: $0) }.sorted().map { profile(for: $0, config: config) }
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
