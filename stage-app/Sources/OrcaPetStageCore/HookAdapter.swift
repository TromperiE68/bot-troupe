import Darwin
import Foundation

// MARK: - Tool Modes & Per-Tool Output Contracts

/// Supported external CLI hook modes for `StageHelper`.
/// Raw values match `HarnessID.integrationKey` 1-to-1.
public enum HookToolMode: String, CaseIterable, Equatable, Sendable {
    case claude
    case codex
    case antigravity
    case cursor
    case gemini
    case dsh
    case opencode

    public var harnessID: HarnessID {
        switch self {
        case .claude: return .claudeCode
        case .codex: return .codex
        case .antigravity: return .antigravity
        case .cursor: return .cursor
        case .gemini: return .geminiCLI
        case .dsh: return .deepseekHarness
        case .opencode: return .openCode
        }
    }

    public var cliFlag: String {
        switch self {
        case .claude: return "--claude-hook"
        case .codex: return "--codex-notify"
        case .antigravity: return "--antigravity-hook"
        case .cursor: return "--cursor-hook"
        case .gemini: return "--gemini-hook"
        case .dsh: return "--dsh-hook"
        case .opencode: return "--opencode-hook"
        }
    }

    public init?(cliFlag: String) {
        switch cliFlag {
        case "--claude-hook": self = .claude
        case "--codex-notify": self = .codex
        case "--antigravity-hook": self = .antigravity
        case "--cursor-hook": self = .cursor
        case "--gemini-hook": self = .gemini
        case "--dsh-hook": self = .dsh
        case "--opencode-hook": self = .opencode
        default: return nil
        }
    }

    /// Hook modes always fail open (exit 0, valid host stdout JSON, no stderr).
    public var alwaysFailsOpen: Bool { true }

    /// Whether this tool mode requires a JSON payload on stdout for every invocation.
    public var requiresJSONStdout: Bool {
        switch self {
        case .antigravity, .cursor, .gemini:
            return true
        case .claude, .codex, .dsh, .opencode:
            return false
        }
    }

    /// Computes the exact stdout JSON string (without trailing newline) required by the host tool.
    /// Returns `nil` when the host expects no stdout output.
    public func stdoutJSON(argvEvent: String? = nil, stdinEvent: String? = nil) -> String? {
        switch self {
        case .antigravity, .gemini:
            return "{}"
        case .cursor:
            let candidate = Self.nonEmpty(argvEvent) ?? Self.nonEmpty(stdinEvent)
            if let candidate, Self.normalizeEventToken(candidate) == "beforesubmitprompt" {
                return #"{"continue": true}"#
            }
            return "{}"
        case .claude, .codex, .dsh, .opencode:
            return nil
        }
    }

    /// Safe fallback stdout JSON emitted when stdin parsing, timeouts, or CLI validation fail open.
    public func fallbackStdoutJSON(argvEvent: String? = nil) -> String? {
        stdoutJSON(argvEvent: argvEvent, stdinEvent: nil)
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func normalizeEventToken(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }
}

/// Resolves canonical `HarnessID` from legacy aliases per `docs/events.md` §4.
/// Unknown names strictly isolate into `.external`.
public enum HookHarnessResolver {
    public static func resolve(raw: String?) -> HarnessID {
        guard let normalized = BotIdNormalizer.normalize(raw) else {
            return .external
        }
        switch normalized {
        case "claude", "claude-code", "claude_code":
            return .claudeCode
        case "codex":
            return .codex
        case "dsh", "deepseek", "deepseek-harness", "deepseek_harness":
            return .deepseekHarness
        case "antigravity", "agy":
            return .antigravity
        case "cursor":
            return .cursor
        case "gemini", "gemini-cli", "gemini_cli":
            return .geminiCLI
        case "opencode", "open-code", "open_code":
            return .openCode
        case "orca", "orca-plugin", "orca_plugin":
            return .orca
        default:
            return .external
        }
    }
}

// MARK: - Safety Limits & Timeout Defaults (Aligned to StageProtocol)

public enum HookLimits {
    public static let maxStdinBytes: Int = StageProtocol.maxPayloadBytes
    public static let maxArgJSONBytes: Int = StageProtocol.maxPayloadBytes
    public static let maxJSONDepth: Int = 32
    public static let maxEventIdLength: Int = StageProtocol.maxEventIdLength
    public static let maxIdentifierLength: Int = StageProtocol.maxIdentifierLength
    public static let maxBasenameLength: Int = StageProtocol.maxBasenameLength
    public static let maxDisplayNameLength: Int = StageProtocol.maxDisplayNameLength
    public static let maxBundleIdLength: Int = StageProtocol.maxBundleIdLength
    public static let maxMessageLength: Int = StageInteraction.maxSummaryLength
    public static let maxBubbleLength: Int = 512
    public static let maxEventNameLength: Int = 64
    public static let maxErrorMessageLength: Int = 120
    public static let maxRawScanMultiplier: Int = 8
    public static let minRawScanLength: Int = 1024
    public static let maxTokenFileBytes: Int = 512
    public static let maxInfoPlistBytes: Int = 256 * 1024
    public static let maxHTTPResponseBytes: Int = 4096
    public static let maxAncestorWalkDepth: Int = 32

    public static let loopbackHost: String = "127.0.0.1"
    public static let defaultPort: UInt16 = StageProtocol.defaultPort
    public static let defaultConnectTimeoutSec: Double = 0.5
    public static let defaultRequestTimeoutSec: Double = 1.2

    public static let defaultStdinInitialTimeoutMs: Int32 = 350
    public static let defaultStdinChunkTimeoutMs: Int32 = 120
    public static let defaultStdinTotalTimeoutMs: Int32 = 550
    public static let defaultStdinChunkSizeBytes: Int = 16_384
}

// MARK: - Text Sanitization, Basenames, Identifiers & Redaction

public enum HookTextSanitizer {
    /// Sanitizes single-line text by stripping control characters, collapsing whitespace, and capping length.
    /// Pre-caps raw input to avoid unbounded scanning on oversized strings.
    public static func sanitizeLine(_ raw: String?, limit: Int) -> String {
        guard let raw, limit > 0 else { return "" }
        let scanCap = max(HookLimits.minRawScanLength, limit * HookLimits.maxRawScanMultiplier)
        let bounded = raw.count > scanCap ? String(raw.prefix(scanCap)) : raw
        return StageInteraction.sanitizeSummary(bounded, maxLength: limit)
    }

    /// Sanitizes an optional display label (no control chars, max 48 chars per `StageProtocol.maxDisplayNameLength`).
    public static func sanitizeDisplayName(_ raw: String?) -> String? {
        let cleaned = sanitizeLine(raw, limit: HookLimits.maxDisplayNameLength)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Sanitizes a strict protocol identifier (rejects control, bidi, path-separator, and internal whitespace characters).
    public static func sanitizeIdentifier(
        _ raw: String?,
        limit: Int = HookLimits.maxIdentifierLength
    ) -> String? {
        guard let raw, limit > 0 else { return nil }
        let scanCap = max(HookLimits.minRawScanLength, limit * HookLimits.maxRawScanMultiplier)
        guard raw.count <= scanCap else { return nil }
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard !trimmed.isEmpty, trimmed.count <= limit else { return nil }
        var out = ""
        out.reserveCapacity(trimmed.count)
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v < 0x20
                || (v >= 0x7F && v <= 0x9F)
                || (v >= 0x200B && v <= 0x200F)
                || (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069)
                || v == 0xFEFF
                || v == 0x2F
                || v == 0x5C
                || scalar.properties.isWhitespace {
                return nil
            }
            if out.count >= limit {
                return nil
            }
            out.unicodeScalars.append(scalar)
        }
        return out.isEmpty ? nil : out
    }

    /// Validates a `parent_session_id` candidate strictly against `StageProtocol.maxIdentifierLength` (128).
    /// Preserves the exact raw value (no added prefix) and rejects `"default"`.
    public static func sanitizeParentSessionId(_ raw: String?) -> String? {
        guard let sanitized = sanitizeIdentifier(raw, limit: StageProtocol.maxIdentifierLength),
              sanitized.lowercased() != "default" else {
            return nil
        }
        return SessionKey.normalizeOrcaSessionHandle(sanitized)
    }

    /// Sanitizes an event/tool name label by stripping control chars and capping length (never rejects spaces inside tool names).
    public static func sanitizeLabel(_ raw: String?, limit: Int = HookLimits.maxIdentifierLength) -> String? {
        let cleaned = sanitizeLine(raw, limit: limit)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Validates an upstream event ID strictly (`1...128` chars, no control chars or whitespace).
    public static func validateEventId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= HookLimits.maxEventIdLength,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0.properties.isWhitespace }) else {
            return nil
        }
        return trimmed
    }

    /// Extracts a clean directory basename from an absolute/relative path and immediately discards the prefix.
    /// Rejects `.`, `..`, slashes, backslashes, control chars, `~`, and bare user home roots (`/Users/<name>`, `/home/<name>`).
    public static func extractBasename(fromPath raw: String?, currentHome: String? = nil) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }

        // Normalize repeated/trailing separators and refuse bare home directories to avoid leaking usernames.
        let unified = trimmed.replacingOccurrences(of: "\\", with: "/")
        let collapsedParts = unified.split(separator: "/", omittingEmptySubsequences: true)
        guard !collapsedParts.isEmpty else { return nil }
        let stripped = "/" + collapsedParts.joined(separator: "/")
        if unified == "~" || unified == "." || unified == ".." {
            return nil
        }
        if let home = currentHome, !home.isEmpty {
            let homeParts = home.replacingOccurrences(of: "\\", with: "/").split(separator: "/", omittingEmptySubsequences: true)
            if !homeParts.isEmpty && collapsedParts == homeParts {
                return nil
            }
        }
        if unified.hasPrefix("/") && isBareHomeDirectoryPath(stripped) {
            return nil
        }

        guard let lastSub = collapsedParts.last else { return nil }
        let candidate = String(lastSub).trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = candidate.count > HookLimits.maxBasenameLength
            ? String(candidate.prefix(HookLimits.maxBasenameLength)).trimmingCharacters(in: .whitespacesAndNewlines)
            : candidate
        guard Event.isSafeBasename(bounded) else { return nil }
        return bounded
    }

    /// Validates an already-extracted basename strictly via `Event.isSafeBasename`.
    public static func validateBasename(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Event.isSafeBasename(trimmed) else { return nil }
        return trimmed
    }

    /// Validates a reverse-DNS macOS bundle identifier. Rejects plain harness slugs, paths, spaces, and control chars.
    public static func validateBundleIdentifier(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Event.isSafeBundleId(trimmed), trimmed.contains(".") else { return nil }
        let segments = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return nil }
        for seg in segments {
            guard !seg.isEmpty else { return nil }
            let valid = seg.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (v >= 0x30 && v <= 0x39)
                    || (v >= 0x41 && v <= 0x5A)
                    || (v >= 0x61 && v <= 0x7A)
                    || v == 0x2D
                    || v == 0x5F
            }
            if !valid {
                return nil
            }
        }
        return trimmed
    }

    /// Sanitizes an error message so it cannot leak bearer tokens, home directory paths, or control characters.
    public static func sanitizeErrorMessage(_ raw: String, limit: Int = HookLimits.maxErrorMessageLength) -> String {
        var text = sanitizeLine(raw, limit: max(limit * 2, HookLimits.minRawScanLength))
        text = redactBearerTokens(in: text)
        text = redactPaths(in: text)
        text = sanitizeLine(text, limit: limit)
        return text.isEmpty ? "helper error" : text
    }

    private static func isBareHomeDirectoryPath(_ path: String) -> Bool {
        for prefix in ["/Users/", "/home/"] where path.hasPrefix(prefix) {
            let rest = path.dropFirst(prefix.count)
            if !rest.isEmpty && !rest.contains("/") {
                return true
            }
        }
        return false
    }

    private static func redactBearerTokens(in input: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "(?i)bearer\\s+[A-Za-z0-9._~+/=-]+"
        ) else {
            return input
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: "Bearer [REDACTED]")
    }

    private static func redactPaths(in input: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "(?:/Users/[^\\s\"']+|/home/[^\\s\"']+)"
        ) else {
            return input
        }
        let ns = input as NSString
        let matches = regex.matches(in: input, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        var result = input
        for match in matches.reversed() {
            guard let swiftRange = Range(match.range, in: result) else { continue }
            let redacted = PathRedactor.redact(String(result[swiftRange]))
            result.replaceSubrange(swiftRange, with: redacted)
        }
        return result
    }
}

// MARK: - Host Metadata Resolver (GUI Ancestor Walk + Safe Env Fallback, No Orca Fallback)

public struct HookProcessRecord: Equatable, Sendable {
    public let pid: Int32
    public let parentPid: Int32
    public let executablePath: String
    public let startedAtMs: Int64?

    public init(pid: Int32, parentPid: Int32, executablePath: String, startedAtMs: Int64? = nil) {
        self.pid = pid
        self.parentPid = parentPid
        self.executablePath = executablePath
        self.startedAtMs = startedAtMs
    }
}

public protocol HookProcessProviding: Sendable {
    func currentParentPID() -> Int32
    func processRecord(for pid: Int32) -> HookProcessRecord?
    func bundleIdentifier(forAppURL appURL: URL) -> String?
}

/// Real macOS process tree inspector backed by `libproc` (`proc_pidinfo` / `proc_pidpath`).
public struct DarwinProcessProvider: HookProcessProviding {
    public init() {}

    public func currentParentPID() -> Int32 {
        Darwin.getppid()
    }

    public func processRecord(for pid: Int32) -> HookProcessRecord? {
        guard pid > 1 else { return nil }

        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
        guard rc == bsdSize else { return nil }

        let reportedPid = Int32(exactly: bsdInfo.pbi_pid) ?? 0
        let ppid = Int32(bsdInfo.pbi_ppid)
        let startSecRaw = UInt64(bsdInfo.pbi_start_tvsec)
        let startUsecRaw = UInt64(bsdInfo.pbi_start_tvusec)
        let startedAtMs: Int64?
        if startSecRaw > 0 && startSecRaw < UInt64(StageProtocol.maxSafeJSONInteger / 1_000) {
            startedAtMs = Int64(startSecRaw) * 1_000 + Int64(min(startUsecRaw, 999_999) / 1_000)
        } else {
            startedAtMs = nil
        }

        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        guard pathLen > 0 else { return nil }
        let execPath = String(cString: pathBuf)

        return HookProcessRecord(pid: reportedPid, parentPid: ppid, executablePath: execPath, startedAtMs: startedAtMs)
    }

    public func bundleIdentifier(forAppURL appURL: URL) -> String? {
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
        let fd = Darwin.open(infoURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              st.st_size <= HookLimits.maxInfoPlistBytes else {
            return nil
        }

        let size = Int(st.st_size)
        var data = Data(count: size)
        let readBytes = data.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            var total = 0
            while total < size {
                let n = Darwin.read(fd, base.advanced(by: total), size - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return -1
                }
            }
            return total
        }
        guard readBytes > 0 else { return nil }
        if readBytes < size {
            data.removeSubrange(readBytes..<size)
        }

        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let rawBundle = plist["CFBundleIdentifier"] as? String else {
            return nil
        }
        return HookTextSanitizer.validateBundleIdentifier(rawBundle)
    }
}

public struct HookHostMetadata: Equatable, Sendable {
    public let bundleId: String
    public let pid: Int32?
    public let startedAtMs: Int64?
    public let confidence: HostBindingConfidence

    public init(
        bundleId: String,
        pid: Int32? = nil,
        startedAtMs: Int64? = nil,
        confidence: HostBindingConfidence
    ) {
        self.bundleId = bundleId
        self.pid = pid
        self.startedAtMs = startedAtMs
        self.confidence = confidence
    }

    public static func validPID(_ raw: Int32?) -> Int32? {
        guard let raw, raw > 0 else { return nil }
        return raw
    }

    public static func validStartedAtMs(_ raw: Int64?) -> Int64? {
        guard let raw, raw > 0, UInt64(raw) <= StageProtocol.maxSafeJSONInteger else { return nil }
        return raw
    }

    /// Returns validated wire fields, or `(nil, nil, nil)` if the pairing is incomplete,
    /// out of range, or conflicts with `confidence` (never downgrades a partial PID pair to bundle-only).
    public var validatedWireFields: (bundleId: String?, pid: Int32?, startedAtMs: Int64?) {
        guard let validBundle = HookTextSanitizer.validateBundleIdentifier(bundleId) else {
            return (nil, nil, nil)
        }
        switch confidence {
        case .exactPID:
            guard let validPid = Self.validPID(pid),
                  let validStart = Self.validStartedAtMs(startedAtMs) else {
                return (nil, nil, nil)
            }
            return (validBundle, validPid, validStart)
        case .bundleOnly, .terminalHint:
            guard pid == nil, startedAtMs == nil else {
                return (nil, nil, nil)
            }
            return (validBundle, nil, nil)
        case .unbound:
            return (nil, nil, nil)
        }
    }
}

/// Resolves real local GUI host metadata while rejecting SSH/remote ambiguity, stale multiplexer env hints,
/// Electron helper bundles, harness slugs, and any fallback to Orca.
public enum HookHostMetadataResolver {
    /// Explicit allowlist for environment-hint fallback only (`__CFBundleIdentifier` / `TERM_PROGRAM`).
    /// Direct GUI ancestor walks can discover any legitimate interactive `.app` bundle automatically.
    public static let knownHostBundleIds: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp-Preview",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf",
        "dev.zed.Zed",
        "com.jetbrains.intellij",
        "com.jetbrains.pycharm",
        "com.jetbrains.WebStorm",
        "com.jetbrains.goland",
        "com.jetbrains.CLion",
        "com.jetbrains.RustRover",
        "com.stablyai.orca",
        "com.openai.codex",
        "com.anthropic.claudefordesktop",
        "com.deepseek.dsh",
        "com.google.antigravity"
    ]

    private static let canonicalBundleByLower: [String: String] = {
        var map: [String: String] = [:]
        for id in knownHostBundleIds {
            map[id.lowercased()] = id
        }
        return map
    }()

    private static let termProgramToBundle: [String: String] = [
        "apple_terminal": "com.apple.Terminal",
        "iterm.app": "com.googlecode.iterm2",
        "iterm2": "com.googlecode.iterm2",
        "ghostty": "com.mitchellh.ghostty",
        "warpterminal": "dev.warp.Warp-Stable",
        "warp": "dev.warp.Warp-Stable",
        "alacritty": "org.alacritty",
        "kitty": "net.kovidgoyal.kitty",
        "wezterm": "com.github.wez.wezterm",
        "hyper": "co.zeit.hyper",
        "tabby": "org.tabby",
        "zed": "dev.zed.Zed",
        "vscode": "com.microsoft.VSCode",
        "vscode-insiders": "com.microsoft.VSCodeInsiders"
    ]

    private static let remoteEnvKeys = ["SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT", "MOSH_CONNECTION"]
    private static let multiplexerEnvKeys = ["TMUX", "STY", "ZELLIJ", "ZELLIJ_SESSION_NAME"]

    public static func isRemoteSession(environment: [String: String]) -> Bool {
        for key in remoteEnvKeys {
            if let val = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                return true
            }
        }
        return false
    }

    public static func isMultiplexedSession(environment: [String: String]) -> Bool {
        for key in multiplexerEnvKeys {
            if let val = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                return true
            }
        }
        if let term = environment["TERM_PROGRAM"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           term == "tmux" || term == "screen" {
            return true
        }
        return false
    }

    private enum AncestorResolution {
        case verified(HookHostMetadata)
        case unreliable
        case none
    }

    public static func resolve(
        overrideBundle: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processProvider: HookProcessProviding = DarwinProcessProvider()
    ) -> HookHostMetadata? {
        // Explicit valid reverse-DNS bundle ID override (never accepts harness slugs or paths).
        if let overrideBundle, let validated = HookTextSanitizer.validateBundleIdentifier(overrideBundle) {
            if !isRemoteSession(environment: environment),
               case .unreliable = resolveAncestorOutcome(processProvider: processProvider) {
                return nil
            }
            return HookHostMetadata(bundleId: validated, confidence: .bundleOnly)
        }

        // Refuse host attribution when running under remote SSH / Mosh ambiguity.
        if isRemoteSession(environment: environment) {
            return nil
        }

        // 1. Prefer trusted local GUI ancestor process (requires exact paired PID + start timestamp).
        switch resolveAncestorOutcome(processProvider: processProvider) {
        case .verified(let ancestor):
            return ancestor
        case .unreliable:
            // Drop untrusted/incomplete ancestor metadata instead of downgrading or re-inferring via env hints.
            return nil
        case .none:
            break
        }

        // 2. Refuse stale terminal env hints inside tmux/screen/zellij multiplexers.
        if isMultiplexedSession(environment: environment) {
            return nil
        }

        // 3. Safe allowlisted __CFBundleIdentifier hint (no fabricated PID/start time).
        if let rawCF = environment["__CFBundleIdentifier"],
           let validCF = HookTextSanitizer.validateBundleIdentifier(rawCF),
           let canonical = canonicalBundleByLower[validCF.lowercased()] {
            return HookHostMetadata(bundleId: canonical, confidence: .terminalHint)
        }

        // 4. Safe allowlisted TERM_PROGRAM mapping (guards against Cursor reporting TERM_PROGRAM=vscode).
        if let rawTerm = environment["TERM_PROGRAM"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawTerm.isEmpty {
            if rawTerm == "vscode",
               let trace = environment["CURSOR_TRACE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trace.isEmpty {
                return nil
            }
            if let mapped = termProgramToBundle[rawTerm] {
                return HookHostMetadata(bundleId: mapped, confidence: .terminalHint)
            }
        }

        // Strictly never fall back to Orca (`StageProtocol.allowHostFallbackToOrca == false`).
        return nil
    }

    public static func resolveFromAncestors(
        processProvider: HookProcessProviding,
        startPID: Int32? = nil
    ) -> HookHostMetadata? {
        if case .verified(let ancestor) = resolveAncestorOutcome(processProvider: processProvider, startPID: startPID) {
            return ancestor
        }
        return nil
    }

    private static func resolveAncestorOutcome(
        processProvider: HookProcessProviding,
        startPID: Int32? = nil
    ) -> AncestorResolution {
        var pid = startPID ?? processProvider.currentParentPID()
        var visited: Set<Int32> = []
        var depth = 0

        while pid > 1 && depth < HookLimits.maxAncestorWalkDepth {
            guard visited.insert(pid).inserted else { break }
            depth += 1

            guard let record = processProvider.processRecord(for: pid) else {
                break
            }
            // Reject conflicting PID responses immediately so stale env hints are never consulted.
            guard record.pid == pid else {
                return .unreliable
            }
            if let appURL = topLevelInteractiveAppURL(forExecutablePath: record.executablePath) {
                guard let bundleId = processProvider.bundleIdentifier(forAppURL: appURL),
                      let validBundle = HookTextSanitizer.validateBundleIdentifier(bundleId),
                      let validPid = HookHostMetadata.validPID(record.pid),
                      let validStart = HookHostMetadata.validStartedAtMs(record.startedAtMs) else {
                    return .unreliable
                }
                return .verified(HookHostMetadata(
                    bundleId: validBundle,
                    pid: validPid,
                    startedAtMs: validStart,
                    confidence: .exactPID
                ))
            }
            pid = record.parentPid
        }
        return .none
    }

    /// Returns the enclosing `.app` URL only when the executable belongs directly to a top-level interactive app
    /// (skips Electron/macOS nested helpers under Frameworks/PlugIns/XPCServices/Helpers and `/System/Library/`).
    static func topLevelInteractiveAppURL(forExecutablePath path: String) -> URL? {
        let marker = ".app/Contents/MacOS/"
        guard let range = path.range(of: marker) else { return nil }
        let nestedMarkers = [
            "/Contents/Frameworks/",
            "/Contents/PlugIns/",
            "/Contents/XPCServices/",
            "/Contents/Helpers/",
            "/Contents/Library/"
        ]
        if nestedMarkers.contains(where: { path.contains($0) }) {
            return nil
        }
        if path.hasPrefix("/System/Library/") {
            return nil
        }
        let appPath = String(path[..<range.lowerBound]) + ".app"
        return URL(fileURLWithPath: appPath, isDirectory: true)
    }
}

// MARK: - Bounded Stateless Stdin Reader

public struct HookStdinPolicy: Equatable, Sendable {
    public let maxBytes: Int
    public let initialTimeoutMs: Int32
    public let chunkTimeoutMs: Int32
    public let totalTimeoutMs: Int32
    public let chunkSizeBytes: Int

    public static let `default` = HookStdinPolicy(
        maxBytes: HookLimits.maxStdinBytes,
        initialTimeoutMs: HookLimits.defaultStdinInitialTimeoutMs,
        chunkTimeoutMs: HookLimits.defaultStdinChunkTimeoutMs,
        totalTimeoutMs: HookLimits.defaultStdinTotalTimeoutMs,
        chunkSizeBytes: HookLimits.defaultStdinChunkSizeBytes
    )

    public init(
        maxBytes: Int = HookLimits.maxStdinBytes,
        initialTimeoutMs: Int32 = HookLimits.defaultStdinInitialTimeoutMs,
        chunkTimeoutMs: Int32 = HookLimits.defaultStdinChunkTimeoutMs,
        totalTimeoutMs: Int32 = HookLimits.defaultStdinTotalTimeoutMs,
        chunkSizeBytes: Int = HookLimits.defaultStdinChunkSizeBytes
    ) {
        self.maxBytes = max(1, maxBytes)
        self.initialTimeoutMs = max(1, initialTimeoutMs)
        self.chunkTimeoutMs = max(1, chunkTimeoutMs)
        self.totalTimeoutMs = max(1, totalTimeoutMs)
        self.chunkSizeBytes = max(1, min(chunkSizeBytes, 65_536))
    }
}

public struct HookStdinReadResult: Equatable, Sendable, CustomStringConvertible {
    public let data: Data
    public let truncated: Bool
    public let timedOut: Bool
    public let isTTY: Bool
    public let readError: Bool

    public init(
        data: Data,
        truncated: Bool = false,
        timedOut: Bool = false,
        isTTY: Bool = false,
        readError: Bool = false
    ) {
        self.data = data
        self.truncated = truncated
        self.timedOut = timedOut
        self.isTTY = isTTY
        self.readError = readError
    }

    public var utf8String: String {
        String(decoding: data, as: UTF8.self)
    }

    public var description: String {
        "HookStdinReadResult(bytes: \(data.count), truncated: \(truncated), timedOut: \(timedOut), isTTY: \(isTTY), readError: \(readError))"
    }
}

/// Reads stdin without global state, temp files, locks, or `F_SETFL` mutation on shared descriptors.
/// Uses `poll(2)` instead of `select(2)` to avoid the 1024-fd `FD_SETSIZE` limit.
public enum HookStdinReader {
    public static func readStandardInput(policy: HookStdinPolicy = .default) -> HookStdinReadResult {
        read(fd: STDIN_FILENO, policy: policy)
    }

    public static func read(fd: Int32, policy: HookStdinPolicy = .default) -> HookStdinReadResult {
        guard fd >= 0 else {
            return HookStdinReadResult(data: Data(), readError: true)
        }
        if isatty(fd) != 0 {
            return HookStdinReadResult(data: Data(), isTTY: true)
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            return HookStdinReadResult(data: Data(), readError: true)
        }

        let isRegularFile = (st.st_mode & S_IFMT) == S_IFREG
        let deadlineNs = monotonicNowNs() &+ (UInt64(policy.totalTimeoutMs) * 1_000_000)
        var buffer = Data()
        var scratch = [UInt8](repeating: 0, count: policy.chunkSizeBytes)
        var truncated = false
        var timedOut = false
        var readError = false

        while true {
            let remainingBytes = policy.maxBytes - buffer.count
            if remainingBytes <= 0 {
                if probeHasMoreBytes(fd: fd, isRegularFile: isRegularFile) {
                    truncated = true
                }
                break
            }

            let nowNs = monotonicNowNs()
            if nowNs >= deadlineNs {
                timedOut = true
                break
            }
            let remainingMs = Int32(min(Int64((deadlineNs - nowNs + 999_999) / 1_000_000), Int64(Int32.max)))

            if !isRegularFile {
                let perWaitMs = min(remainingMs, buffer.isEmpty ? policy.initialTimeoutMs : policy.chunkTimeoutMs)
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let pollRC = Darwin.poll(&pfd, 1, max(1, perWaitMs))
                if pollRC < 0 {
                    if errno == EINTR {
                        continue
                    }
                    readError = true
                    break
                }
                if pollRC == 0 {
                    timedOut = true
                    break
                }
                let revents = Int32(pfd.revents)
                if (revents & POLLNVAL) != 0 {
                    readError = true
                    break
                }
                if (revents & POLLERR) != 0 && (revents & POLLIN) == 0 {
                    readError = true
                    break
                }
                if (revents & POLLIN) == 0 && (revents & POLLHUP) != 0 {
                    break
                }
            }

            let requestCount = min(scratch.count, remainingBytes + 1)
            let bytesRead: Int = scratch.withUnsafeMutableBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(fd, base, requestCount)
            }

            if bytesRead == 0 {
                break
            }
            if bytesRead < 0 {
                if errno == EINTR {
                    continue
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if isRegularFile {
                        break
                    }
                    continue
                }
                readError = true
                break
            }

            if bytesRead > remainingBytes {
                buffer.append(contentsOf: scratch[0..<remainingBytes])
                truncated = true
                break
            }
            buffer.append(contentsOf: scratch[0..<bytesRead])
        }

        return HookStdinReadResult(
            data: buffer,
            truncated: truncated,
            timedOut: timedOut,
            isTTY: false,
            readError: readError
        )
    }

    private static func probeHasMoreBytes(fd: Int32, isRegularFile: Bool) -> Bool {
        if !isRegularFile {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 0)
            guard rc > 0 else { return false }
            let revents = Int32(pfd.revents)
            guard (revents & POLLIN) != 0 else { return false }
        }
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &byte, 1)
            if n > 0 { return true }
            if n < 0 && errno == EINTR { continue }
            return false
        }
    }

    private static func monotonicNowNs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }
}

// MARK: - Bounded JSON Inspection

public enum HookJSONInspector {
    /// Iterative byte-level depth check preventing stack-overflow DoS before invoking `JSONSerialization`.
    public static func exceedsMaxDepth(_ data: Data, maxDepth: Int = HookLimits.maxJSONDepth) -> Bool {
        let limit = max(1, maxDepth)
        var depth = 0
        var inString = false
        var escaped = false

        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // '\'
                    escaped = true
                } else if byte == 0x22 { // '"'
                    inString = false
                }
                continue
            }

            switch byte {
            case 0x22: // '"'
                inString = true
            case 0x7B, 0x5B: // '{' or '['
                depth += 1
                if depth > limit {
                    return true
                }
            case 0x7D, 0x5D: // '}' or ']'
                if depth > 0 {
                    depth -= 1
                }
            default:
                break
            }
        }
        return false
    }

    public static func isValidJSONObject(
        _ data: Data,
        maxBytes: Int = HookLimits.maxStdinBytes,
        maxDepth: Int = HookLimits.maxJSONDepth
    ) -> Bool {
        parseTopLevelObject(data, maxBytes: maxBytes, maxDepth: maxDepth) != nil
    }

    /// Safely extracts only the hook event name from a bounded JSON payload without surfacing other fields.
    public static func peekEventName(
        from data: Data,
        maxBytes: Int = HookLimits.maxStdinBytes,
        maxDepth: Int = HookLimits.maxJSONDepth
    ) -> String? {
        guard let obj = parseTopLevelObject(data, maxBytes: maxBytes, maxDepth: maxDepth) else {
            return nil
        }
        let topKeys = ["hook_event_name", "hookEventName", "event_name", "eventName", "type", "event"]
        if let found = pickFirstString(in: obj, keys: topKeys) {
            return HookTextSanitizer.sanitizeLabel(found, limit: HookLimits.maxEventNameLength)
        }
        if let nested = obj["event"] as? [String: Any],
           let found = pickFirstString(in: nested, keys: ["type", "name", "event"]) {
            return HookTextSanitizer.sanitizeLabel(found, limit: HookLimits.maxEventNameLength)
        }
        return nil
    }

    static func parseTopLevelObject(
        _ data: Data,
        maxBytes: Int = HookLimits.maxStdinBytes,
        maxDepth: Int = HookLimits.maxJSONDepth
    ) -> [String: Any]? {
        guard !data.isEmpty, data.count <= maxBytes else { return nil }
        guard !exceedsMaxDepth(data, maxDepth: maxDepth) else { return nil }
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: []),
              let obj = raw as? [String: Any] else {
            return nil
        }
        return obj
    }

    fileprivate static func pickFirstString(in obj: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = obj[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }
}

// MARK: - Stateless Seven-Tool Event Normalizer (v2 Allowlist Only)

/// Pure, stateless normalizer transforming upstream hook JSON and legacy CLI invocations
/// into strict v2 `Event` payloads aligned with `StageContracts.swift` and `docs/events.md`.
/// Never reads or writes turn files, never synthesizes sessions/asking/tool counts, and never emits forbidden fields.
public enum HookEventNormalizer {
    private static let ignoredNoiseTools: Set<String> = [
        "update_steps",
        "task_boundary",
        "manage_task"
    ]

    private static let startEvents: Set<String> = [
        "sessionstart", "session_start", "session.created",
        "userpromptsubmit", "user_prompt_submit",
        "beforeagent", "before_agent",
        "beforesubmitprompt", "before_submit_prompt",
        "preinvocation", "pre_invocation"
    ]

    private static let preToolEvents: Set<String> = [
        "pretooluse", "pre_tool_use",
        "beforetool", "before_tool",
        "tool.execute.before",
        "beforeshellexecution", "before_shell_execution",
        "beforereadfile", "before_read_file",
        "beforemcpexecution", "before_mcp_execution"
    ]

    private static let postToolEvents: Set<String> = [
        "posttooluse", "post_tool_use",
        "aftertool", "after_tool",
        "tool.execute.after",
        "aftershellexecution", "after_shell_execution",
        "afterfileedit", "after_file_edit", "file.edited",
        "aftermcpexecution", "after_mcp_execution"
    ]

    private static let postToolFailEvents: Set<String> = [
        "posttoolusefailure", "post_tool_use_failure"
    ]

    private static let compactEvents: Set<String> = [
        "precompact", "pre_compact",
        "precompress", "pre_compress",
        "session.compacted"
    ]

    private static let askingEvents: Set<String> = [
        "permissionrequest", "permission_request",
        "elicitation",
        "permission.asked", "permission.updated", "question.asked"
    ]

    private static let failStopEvents: Set<String> = [
        "stopfailure", "stop_failure",
        "interrupt",
        "session.error"
    ]

    private static let stopEvents: Set<String> = [
        "stop", "afteragent", "after_agent",
        "sessionend", "session_end",
        "session.idle",
        "agent_turn_complete", "turn_complete", "done",
        "subagentstop", "subagent_stop"
    ]

    private static let cancelWords: Set<String> = [
        "cancel", "cancelled", "canceled",
        "user_cancel", "user_canceled", "user_cancelled"
    ]

    private static let failureWords: Set<String> = [
        "error", "failed", "failure",
        "abort", "aborted",
        "interrupt", "interrupted",
        "stop_failure", "denied"
    ]

    /// Resolves `parent_session_id` from Orca-exported agent PTY variables strictly:
    /// `ORCA_AGENT_SESSION_ID` takes priority over `ORCA_TERMINAL_HANDLE`.
    /// Never guesses from cwd or running apps and never adds extra prefixes.
    /// If `ORCA_AGENT_SESSION_ID` is present (non-empty) but invalid, returns `nil` without masking it.
    public static func resolveEnvironmentParentSessionId(environment: [String: String]) -> String? {
        if let rawAgent = environment["ORCA_AGENT_SESSION_ID"],
           !rawAgent.trimmingCharacters(in: CharacterSet(charactersIn: " ")).isEmpty {
            return HookTextSanitizer.sanitizeParentSessionId(rawAgent)
        }
        if let rawTerminal = environment["ORCA_TERMINAL_HANDLE"],
           !rawTerminal.trimmingCharacters(in: CharacterSet(charactersIn: " ")).isEmpty {
            return HookTextSanitizer.sanitizeParentSessionId(rawTerminal)
        }
        return nil
    }

    public static func normalizeHook(
        invocation: HookInvocation,
        rawJSON: Data?,
        hostMetadata: HookHostMetadata?,
        nowMs: Int64 = currentEpochMs(),
        currentHome: String? = nil,
        environment: [String: String] = [:]
    ) -> Event? {
        let obj: [String: Any]
        if let rawJSON, !rawJSON.isEmpty {
            if let parsed = HookJSONInspector.parseTopLevelObject(
                rawJSON,
                maxBytes: HookLimits.maxStdinBytes,
                maxDepth: HookLimits.maxJSONDepth
            ) {
                obj = parsed
            } else if invocation.overrides.state != nil {
                // Allow explicit state override (e.g. --claude-hook done) even when stdin JSON is malformed.
                obj = [:]
            } else {
                return nil
            }
        } else {
            obj = [:]
        }

        let nestedEvent = obj["event"] as? [String: Any] ?? [:]
        let props: [String: Any]
        if let directProps = obj["properties"] as? [String: Any] {
            props = directProps
        } else if let nestedProps = nestedEvent["properties"] as? [String: Any] {
            props = nestedProps
        } else {
            props = [:]
        }

        let evRaw = invocation.event
            ?? HookJSONInspector.pickFirstString(in: obj, keys: ["hook_event_name", "hookEventName", "event_name", "eventName", "type", "event"])
            ?? HookJSONInspector.pickFirstString(in: nestedEvent, keys: ["type", "name", "event"])
            ?? ""
        let ev = evRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")

        let toolCallObj = (obj["toolCall"] as? [String: Any]) ?? (obj["tool_call"] as? [String: Any])
        let toolName = invocation.overrides.tool
            ?? HookJSONInspector.pickFirstString(in: obj, keys: ["tool_name", "toolName", "tool"])
            ?? HookJSONInspector.pickFirstString(in: props, keys: ["tool_name", "toolName", "tool"])
            ?? toolCallObj.flatMap { HookJSONInspector.pickFirstString(in: $0, keys: ["name", "tool_name", "toolName", "tool"]) }
        let normalizedTool = toolName.map { normalizeToolToken($0) } ?? ""
        let isNoiseTool = !normalizedTool.isEmpty && ignoredNoiseTools.contains(normalizedTool)

        let isToolEvent = preToolEvents.contains(ev) || postToolEvents.contains(ev) || postToolFailEvents.contains(ev)
        if isToolEvent && isNoiseTool && invocation.overrides.state == nil {
            return nil
        }

        let statusRaw = extractStatusString(obj: obj, props: props)
        let notifType = (HookJSONInspector.pickFirstString(in: obj, keys: ["notification_type", "notificationType", "kind"]) ?? "").lowercased()
        let isCancel = isCancelOutcome(statusRaw: statusRaw, overrideOutcome: invocation.overrides.outcome)
        let isFailure = isFailureOutcome(statusRaw: statusRaw, obj: obj, overrideOutcome: invocation.overrides.outcome)

        var resolvedState: AgentEventState? = invocation.overrides.state
        var resolvedActivity: BotActivityKind? = invocation.overrides.activity
        var resolvedOutcome: EventOutcome? = resolveOutcome(raw: invocation.overrides.outcome)

        if let explicitState = resolvedState {
            if explicitState == .asking && resolvedActivity == nil {
                resolvedActivity = .asking
            }
        } else if startEvents.contains(ev) {
            resolvedState = .working
            resolvedActivity = resolvedActivity ?? .thinking
        } else if compactEvents.contains(ev) {
            resolvedState = .working
            resolvedActivity = resolvedActivity ?? .compacting
        } else if askingEvents.contains(ev) {
            resolvedState = .asking
            resolvedActivity = resolvedActivity ?? .asking
        } else if ev == "notification" {
            // Only emit asking for structured asking notification types; never fabricate asking for generic notifications.
            if notifType == "auth_success" || notifType == "info" {
                resolvedState = .working
                resolvedActivity = resolvedActivity ?? .thinking
            } else if notifType == "idle_prompt" {
                resolvedState = .idle
            } else if isStructuredAskingNotification(notifType) {
                resolvedState = .asking
                resolvedActivity = resolvedActivity ?? .asking
            } else {
                return nil
            }
        } else if preToolEvents.contains(ev) {
            let mapped: BotActivityKind
            if ev == "beforeshellexecution" || ev == "before_shell_execution" {
                mapped = .running_cmd
            } else if ev == "beforereadfile" || ev == "before_read_file" {
                mapped = .reading
            } else {
                mapped = classifyToolActivity(toolName)
            }
            if mapped == .asking {
                resolvedState = .asking
                resolvedActivity = resolvedActivity ?? .asking
            } else {
                resolvedState = .working
                resolvedActivity = resolvedActivity ?? mapped
            }
        } else if postToolEvents.contains(ev) || postToolFailEvents.contains(ev) {
            let mapped: BotActivityKind
            if ev == "aftershellexecution" || ev == "after_shell_execution" {
                mapped = .running_cmd
            } else if ev == "afterfileedit" || ev == "after_file_edit" || ev == "file.edited" {
                mapped = .coding
            } else {
                let classified = classifyToolActivity(toolName)
                // Never re-emit asking once an asking tool completes.
                mapped = (classified == .asking) ? .thinking : classified
            }
            resolvedState = .working
            resolvedActivity = resolvedActivity ?? mapped
        } else if failStopEvents.contains(ev) {
            resolvedState = .failed
            resolvedOutcome = resolvedOutcome ?? .failure
        } else if ev == "session.status" {
            switch statusRaw {
            case "retry", "busy", "running", "working":
                resolvedState = .working
                resolvedActivity = resolvedActivity ?? .thinking
            case "idle":
                resolvedState = .done
                resolvedOutcome = resolvedOutcome ?? .success
            default:
                return nil
            }
        } else if stopEvents.contains(ev) || (invocation.mode == .codex && ev.isEmpty && !obj.isEmpty) {
            if isCancel {
                resolvedState = .idle
                resolvedOutcome = resolvedOutcome ?? .cancellation
            } else if isFailure {
                resolvedState = .failed
                resolvedOutcome = resolvedOutcome ?? .failure
            } else {
                resolvedState = .done
                resolvedOutcome = resolvedOutcome ?? .success
            }
        } else {
            // Do not synthesize state for unrecognized or empty events.
            return nil
        }

        guard let state = resolvedState else { return nil }

        // Only pass through real upstream/CLI tool_count and big_task; never synthesize counters.
        let toolCount: Int? = invocation.overrides.toolCount ?? extractNonNegativeInt(from: obj, keys: ["tool_count", "toolCount"])
        let bigTaskFlag: Bool? = invocation.overrides.bigTask ? true : extractOptionalBool(from: obj, keys: ["big_task", "bigTask"])
        if bigTaskFlag == true && state == .done && resolvedActivity == nil {
            resolvedActivity = .proud
        }

        let eventId = invocation.overrides.eventId
            ?? extractEventId(obj: obj, nestedEvent: nestedEvent)
            ?? generateEventId()
        let occurredAtMs = invocation.overrides.occurredAtMs
            ?? extractTimestampMs(obj: obj, nestedEvent: nestedEvent, props: props)
            ?? nowMs
        let seq = invocation.overrides.seq
            ?? extractSequence(obj: obj, props: props)

        let sessionId = invocation.overrides.sessionId
            ?? extractIdentifier(obj: obj, props: props, topKeys: ["session_id", "sessionId", "conversation_id", "conversationId", "thread_id", "threadId", "thread-id"], propKeys: ["sessionID", "session_id", "sessionId"])
        let turnId = invocation.overrides.turnId
            ?? extractIdentifier(obj: obj, props: props, topKeys: ["turn_id", "turnId", "turn-id", "invocation_id", "invocationId", "generation_id", "generationId"], propKeys: ["turnID", "turn_id", "turnId"])
        let rawParentSessionId = invocation.overrides.parentSessionId.flatMap { HookTextSanitizer.sanitizeParentSessionId($0) }
            ?? extractIdentifier(obj: obj, props: props, topKeys: ["parent_session_id", "parentSessionId", "parent_conversation_id", "parentConversationId"], propKeys: ["parentID", "parent_session_id", "parentSessionId"]).flatMap { HookTextSanitizer.sanitizeParentSessionId($0) }
            ?? resolveEnvironmentParentSessionId(environment: environment)
        let parentSessionId: String? = (rawParentSessionId != nil && rawParentSessionId != sessionId) ? rawParentSessionId : nil
        let callId: String?
        if let overrideCall = invocation.overrides.callId {
            callId = overrideCall
        } else if isToolEvent {
            callId = extractIdentifier(obj: obj, props: props, topKeys: ["tool_use_id", "toolUseId", "call_id", "callId", "tool_call_id", "toolCallId"], propKeys: ["callID", "call_id", "tool_use_id", "toolUseId"])
                ?? toolCallObj.flatMap { HookTextSanitizer.sanitizeIdentifier(HookJSONInspector.pickFirstString(in: $0, keys: ["id", "callId", "call_id", "tool_use_id", "toolUseId"])) }
        } else {
            callId = nil
        }

        let cwdBasename = invocation.overrides.cwdBasename
            ?? extractBasename(obj: obj, props: props, currentHome: currentHome)

        let hostFields = hostMetadata?.validatedWireFields ?? (bundleId: nil, pid: nil, startedAtMs: nil)
        let hostBundle = hostFields.bundleId
        let hostPid = hostFields.pid
        let hostStartedAt = hostFields.startedAtMs

        let event = Event(
            v: StageProtocol.eventVersion,
            type: .agentStatus,
            source: .hook,
            harness: invocation.mode.harnessID,
            eventId: eventId,
            occurredAtMs: occurredAtMs,
            state: state,
            sessionId: sessionId,
            turnId: turnId,
            seq: seq,
            activity: resolvedActivity,
            cwdBasename: cwdBasename,
            hostBundle: hostBundle,
            hostPid: hostPid,
            hostStartedAt: hostStartedAt,
            connectionId: invocation.overrides.connectionId,
            callId: callId,
            parentSessionId: parentSessionId,
            bot: nil, // Never populate bot namespace on non-Orca harnesses.
            displayName: invocation.overrides.displayName,
            outcome: resolvedOutcome,
            toolCount: toolCount,
            bigTask: (bigTaskFlag == true) ? true : nil,
            summary: invocation.overrides.summary,
            bubbleSource: nil
        )
        return event.validate().isEmpty ? event : nil
    }

    public static func normalizeLegacyEvent(
        args: LegacyEventArgs,
        hostMetadata: HookHostMetadata?,
        nowMs: Int64 = currentEpochMs(),
        environment: [String: String] = [:]
    ) -> Event? {
        let source: EventSource
        if let rawSource = args.overrides.source,
           PetEventOrigin.parse(raw: rawSource, defaultOrigin: .external) == .orca {
            source = .orca
        } else {
            source = .hook
        }

        let harness: HarnessID = source == .orca ? .orca : HookHarnessResolver.resolve(raw: args.bot)
        let botNamespace: String? = harness.isOrca ? BotIdNormalizer.normalize(args.bot) : nil
        let activity = args.overrides.activity ?? (args.state == .asking ? .asking : (args.overrides.bigTask && args.state == .done ? .proud : nil))
        let eventId = args.overrides.eventId ?? generateEventId()
        let occurredAtMs = args.overrides.occurredAtMs ?? nowMs
        let rawParentSessionId = args.overrides.parentSessionId.flatMap { HookTextSanitizer.sanitizeParentSessionId($0) }
            ?? (source == .orca ? nil : resolveEnvironmentParentSessionId(environment: environment))
        let parentSessionId: String? = (rawParentSessionId != nil && rawParentSessionId != args.overrides.sessionId) ? rawParentSessionId : nil

        let hostFields = hostMetadata?.validatedWireFields ?? (bundleId: nil, pid: nil, startedAtMs: nil)

        let event = Event(
            v: StageProtocol.eventVersion,
            type: .agentStatus,
            source: source,
            harness: harness,
            eventId: eventId,
            occurredAtMs: occurredAtMs,
            state: args.state,
            sessionId: args.overrides.sessionId,
            turnId: args.overrides.turnId,
            seq: args.overrides.seq,
            activity: activity,
            cwdBasename: args.overrides.cwdBasename,
            hostBundle: hostFields.bundleId,
            hostPid: hostFields.pid,
            hostStartedAt: hostFields.startedAtMs,
            connectionId: args.overrides.connectionId,
            callId: args.overrides.callId,
            parentSessionId: parentSessionId,
            bot: botNamespace,
            displayName: args.overrides.displayName,
            outcome: resolveOutcome(raw: args.overrides.outcome),
            toolCount: args.overrides.toolCount,
            bigTask: args.overrides.bigTask ? true : nil,
            summary: args.overrides.summary,
            bubbleSource: nil
        )
        return event.validate().isEmpty ? event : nil
    }

    public static func currentEpochMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000.0).rounded())
    }

    public static func generateEventId() -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "evt_\(hex)"
    }

    public static func encodeEvent(_ event: Event) -> Data? {
        let sanitizedEvent = sanitizeEventHostFields(event)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(sanitizedEvent),
              data.count <= StageProtocol.maxPayloadBytes else {
            return nil
        }
        return data
    }

    private static func sanitizeEventHostFields(_ event: Event) -> Event {
        let validBundle = event.hostBundle.flatMap { HookTextSanitizer.validateBundleIdentifier($0) }
        let hasAnyIdentity = (event.hostPid != nil || event.hostStartedAt != nil)
        let safeBundle: String?
        let safePid: Int32?
        let safeStart: Int64?
        if hasAnyIdentity {
            if let b = validBundle,
               let p = HookHostMetadata.validPID(event.hostPid),
               let s = HookHostMetadata.validStartedAtMs(event.hostStartedAt) {
                safeBundle = b
                safePid = p
                safeStart = s
            } else {
                safeBundle = nil
                safePid = nil
                safeStart = nil
            }
        } else {
            safeBundle = validBundle
            safePid = nil
            safeStart = nil
        }
        if safeBundle == event.hostBundle && safePid == event.hostPid && safeStart == event.hostStartedAt {
            return event
        }
        return Event(
            v: event.v,
            type: event.type,
            source: event.source,
            harness: event.harness,
            eventId: event.eventId,
            occurredAtMs: event.occurredAtMs,
            state: event.state,
            sessionId: event.sessionId,
            turnId: event.turnId,
            seq: event.seq,
            activity: event.activity,
            cwdBasename: event.cwdBasename,
            hostBundle: safeBundle,
            hostPid: safePid,
            hostStartedAt: safeStart,
            connectionId: event.connectionId,
            callId: event.callId,
            parentSessionId: event.parentSessionId,
            bot: event.bot,
            displayName: event.displayName,
            outcome: event.outcome,
            toolCount: event.toolCount,
            bigTask: event.bigTask,
            summary: event.summary,
            bubbleSource: event.bubbleSource,
            providerSessionDigest: event.providerSessionDigest,
            adapterProvider: event.adapterProvider
        )
    }

    private static func normalizeToolToken(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: ".", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    private static func classifyToolActivity(_ raw: String?) -> BotActivityKind {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .thinking
        }
        let norm = normalizeToolToken(raw)
        if norm.contains("request_user_input")
            || norm.contains("ask_user")
            || norm.contains("ask_question")
            || norm.contains("askuserquestion")
            || norm.contains("confirm_action")
            || norm.contains("elicitation")
            || norm.contains("permission")
            || norm.contains("approval") {
            return .asking
        }
        return BotActivityKind.classify(toolName: raw) ?? .thinking
    }

    private static func isStructuredAskingNotification(_ notifType: String) -> Bool {
        guard !notifType.isEmpty else { return false }
        if notifType == "permission_prompt"
            || notifType == "elicitation_dialog"
            || notifType == "toolpermission"
            || notifType == "tool_permission"
            || notifType == "asking" {
            return true
        }
        return notifType.contains("permission")
            || notifType.contains("elicitation")
            || notifType.contains("approval")
            || notifType.contains("question")
    }

    private static func extractStatusString(obj: [String: Any], props: [String: Any]) -> String {
        if let top = HookJSONInspector.pickFirstString(
            in: obj,
            keys: ["terminationReason", "termination_reason", "status", "outcome", "stop_reason", "stopReason", "reason"]
        ) {
            return top.lowercased()
        }
        if let statusDict = props["status"] as? [String: Any],
           let nested = HookJSONInspector.pickFirstString(in: statusDict, keys: ["type", "state"]) {
            return nested.lowercased()
        }
        if let propStatus = props["status"] as? String {
            return propStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return ""
    }

    private static func isCancelOutcome(statusRaw: String, overrideOutcome: String?) -> Bool {
        let overrideLower = overrideOutcome?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return cancelWords.contains(statusRaw)
            || statusRaw.hasSuffix("_user_canceled")
            || statusRaw.hasSuffix("_user_cancelled")
            || statusRaw.hasSuffix("_canceled")
            || statusRaw.hasSuffix("_cancelled")
            || cancelWords.contains(overrideLower)
    }

    private static func isFailureOutcome(statusRaw: String, obj: [String: Any], overrideOutcome: String?) -> Bool {
        let overrideLower = overrideOutcome?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let hasErrorBool = (JSONTypeHelper.bool(obj["is_error"]) == true) || (JSONTypeHelper.bool(obj["error"]) == true)
        let hasErrorObj = (obj["error"] as? [String: Any] != nil)
        let hasErrorStr = (obj["error"] as? String).map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        return failureWords.contains(statusRaw)
            || statusRaw.hasSuffix("_error")
            || statusRaw.hasSuffix("_failed")
            || statusRaw.hasSuffix("_failure")
            || failureWords.contains(overrideLower)
            || hasErrorBool
            || hasErrorObj
            || hasErrorStr
    }

    private static func resolveOutcome(raw: String?) -> EventOutcome? {
        guard let raw else { return nil }
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if lower == "success" || lower == "ok" || lower == "completed" {
            return .success
        }
        if cancelWords.contains(lower) || lower == "cancellation" {
            return .cancellation
        }
        if failureWords.contains(lower) || lower == "fail" {
            return .failure
        }
        return nil
    }

    private static func extractEventId(obj: [String: Any], nestedEvent: [String: Any]) -> String? {
        let candidates = [
            HookJSONInspector.pickFirstString(in: obj, keys: ["event_id", "eventId", "hook_event_id", "hookEventId", "uuid"]),
            HookJSONInspector.pickFirstString(in: nestedEvent, keys: ["event_id", "eventId", "id", "uuid"])
        ]
        for candidate in candidates {
            if let valid = HookTextSanitizer.validateEventId(candidate) {
                return valid
            }
        }
        return nil
    }

    private static func extractTimestampMs(obj: [String: Any], nestedEvent: [String: Any], props: [String: Any]) -> Int64? {
        let keys = ["occurred_at_ms", "occurredAtMs", "timestamp_ms", "timestampMs", "timestamp"]
        for source in [obj, nestedEvent, props] {
            for key in keys {
                if let ms = parseTimestampValue(source[key]) {
                    return ms
                }
            }
        }
        if let timeObj = props["time"] as? [String: Any] {
            for key in ["updated", "created"] {
                if let ms = parseTimestampValue(timeObj[key]) {
                    return ms
                }
            }
        }
        return nil
    }

    private static func parseTimestampValue(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        if let num = JSONTypeHelper.double(raw), num.isFinite, num > 0 {
            if num < 10_000_000_000.0 {
                return Int64((num * 1_000.0).rounded())
            }
            if num <= Double(StageProtocol.maxSafeJSONInteger) {
                return Int64(num.rounded())
            }
            return nil
        }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let isoFrac = ISO8601DateFormatter()
            isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = isoFrac.date(from: trimmed) {
                let ms = Int64((date.timeIntervalSince1970 * 1_000.0).rounded())
                return ms > 0 ? ms : nil
            }
            let isoBasic = ISO8601DateFormatter()
            if let date = isoBasic.date(from: trimmed) {
                let ms = Int64((date.timeIntervalSince1970 * 1_000.0).rounded())
                return ms > 0 ? ms : nil
            }
        }
        return nil
    }

    private static func extractSequence(obj: [String: Any], props: [String: Any]) -> UInt64? {
        let keys = ["seq", "sequence", "sequence_num", "sequenceNum", "invocationNum", "invocation_num"]
        for source in [obj, props] {
            for key in keys {
                if let num = parseSafeNonNegativeUInt64(source[key]) {
                    return num
                }
            }
        }
        return nil
    }

    private static func parseSafeNonNegativeUInt64(_ raw: Any?) -> UInt64? {
        guard let raw, !JSONTypeHelper.isCFBoolean(raw), let num = raw as? NSNumber else {
            return nil
        }
        let d = num.doubleValue
        guard d.isFinite, d >= 0, d.rounded(.towardZero) == d, d <= Double(StageProtocol.maxSafeJSONInteger) else {
            return nil
        }
        return UInt64(d)
    }

    private static func extractNonNegativeInt(from obj: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let n = JSONTypeHelper.int(obj[key]), n >= 0 {
                return n
            }
        }
        return nil
    }

    private static func extractOptionalBool(from obj: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let b = JSONTypeHelper.bool(obj[key]) {
                return b
            }
        }
        return nil
    }

    private static func extractIdentifier(
        obj: [String: Any],
        props: [String: Any],
        topKeys: [String],
        propKeys: [String]
    ) -> String? {
        if let raw = HookJSONInspector.pickFirstString(in: obj, keys: topKeys),
           let clean = HookTextSanitizer.sanitizeIdentifier(raw) {
            return clean
        }
        if let raw = HookJSONInspector.pickFirstString(in: props, keys: propKeys),
           let clean = HookTextSanitizer.sanitizeIdentifier(raw) {
            return clean
        }
        return nil
    }

    private static func extractBasename(obj: [String: Any], props: [String: Any], currentHome: String?) -> String? {
        if let explicit = HookJSONInspector.pickFirstString(in: obj, keys: ["cwd_basename", "cwdBasename"]),
           let valid = HookTextSanitizer.validateBasename(explicit) {
            return valid
        }
        if let path = HookJSONInspector.pickFirstString(in: obj, keys: ["cwd", "working_directory", "workingDirectory", "workspace_dir", "workspaceDir"])
            ?? HookJSONInspector.pickFirstString(in: props, keys: ["cwd", "directory"]) {
            if let base = HookTextSanitizer.extractBasename(fromPath: path, currentHome: currentHome) {
                return base
            }
        }
        if let ws = obj["workspace"] as? [String: Any],
           let path = HookJSONInspector.pickFirstString(in: ws, keys: ["current_dir", "project_dir", "cwd"]),
           let base = HookTextSanitizer.extractBasename(fromPath: path, currentHome: currentHome) {
            return base
        }
        if let roots = obj["workspace_roots"] as? [Any],
           let first = roots.first as? String,
           let base = HookTextSanitizer.extractBasename(fromPath: first, currentHome: currentHome) {
            return base
        }
        return nil
    }
}

// MARK: - Secure Token Reader & Fixed Loopback Bearer HTTP Transport

public enum HookTokenReadResult: Equatable, Sendable {
    case ok(String)
    case missing
    case insecurePermissions
    case invalidFormat
    case unreadable
}

/// Reads the local auth token securely using `O_NOFOLLOW`, owner check, strict `0600`/`0400` permissions, and bounded size.
public enum HookTokenReader {
    public static func read(from fileURL: URL) -> HookTokenReadResult {
        let path = fileURL.path
        guard !path.isEmpty else { return .missing }

        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT {
                return .missing
            }
            return .unreadable
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            return .unreadable
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .unreadable
        }
        guard st.st_uid == Darwin.getuid() else {
            return .insecurePermissions
        }
        // Reject any group or world permission bits (must be 0600 or 0400 or stricter).
        guard (st.st_mode & 0o077) == 0 else {
            return .insecurePermissions
        }
        guard st.st_size >= 32, st.st_size <= HookLimits.maxTokenFileBytes else {
            return .invalidFormat
        }

        var buffer = [UInt8](repeating: 0, count: HookLimits.maxTokenFileBytes + 1)
        var total = 0
        while total < buffer.count {
            let n = buffer.withUnsafeMutableBufferPointer { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: total), ptr.count - total)
            }
            if n > 0 {
                total += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return .unreadable
            }
        }
        guard total <= HookLimits.maxTokenFileBytes,
              let raw = String(bytes: buffer[0..<total], encoding: .utf8) else {
            return .invalidFormat
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 32, trimmed.count <= 256 else {
            return .invalidFormat
        }
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF-_")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return .invalidFormat
        }
        return .ok(trimmed)
    }
}

public enum HookHTTPResult: Equatable, Sendable {
    case delivered(statusCode: Int)
    case rejectedEndpoint
    case payloadTooLarge
    case httpStatus(Int)
    case connectFailed
    case timedOut
    case ioError
}

public protocol HookHTTPPosting: Sendable {
    func post(endpoint: String, body: Data, bearerToken: String, policy: HookTransportPolicy) -> HookHTTPResult
}

/// Optional capability negotiation for standalone CLI corroboration (`GET /adapters/capabilities`).
/// Implementations must remain strictly loopback-only, short-timeout, and fail-open.
public protocol HookCapabilitiesFetching: Sendable {
    func getCapabilities(bearerToken: String, policy: HookTransportPolicy) -> Data?
}

/// In-memory cache for `GET /adapters/capabilities` matching keys (never written to disk).
public final class AdapterCapabilitiesCache: @unchecked Sendable {
    private struct Entry {
        let matchingKey: String
        let fetchedAtMs: Int64
    }

    private let lock = NSLock()
    private let ttlMs: Int64
    private let failureBackoffMs: Int64
    private var entriesByPort: [UInt16: Entry] = [:]
    private var lastFailureByPort: [UInt16: Int64] = [:]

    public init(ttlMs: Int64 = 60_000, failureBackoffMs: Int64 = 5_000) {
        self.ttlMs = max(1_000, ttlMs)
        self.failureBackoffMs = max(500, failureBackoffMs)
    }

    public func matchingKey(
        fetcher: HookCapabilitiesFetching,
        bearerToken: String,
        policy: HookTransportPolicy,
        nowMs: Int64
    ) -> String? {
        lock.lock()
        if let entry = entriesByPort[policy.port],
           nowMs >= entry.fetchedAtMs,
           nowMs - entry.fetchedAtMs < ttlMs {
            lock.unlock()
            return entry.matchingKey
        }
        if let failedAt = lastFailureByPort[policy.port],
           nowMs >= failedAt,
           nowMs - failedAt < failureBackoffMs {
            lock.unlock()
            return nil
        }
        lock.unlock()

        guard let data = fetcher.getCapabilities(bearerToken: bearerToken, policy: policy),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let key = obj["matching_key"] as? String,
              AdapterTupleDigest.isLowercaseHex64(key),
              (obj["matching_algorithm"] as? String) == AdapterTupleDigest.matchingAlgorithm else {
            lock.lock()
            lastFailureByPort[policy.port] = nowMs
            lock.unlock()
            return nil
        }

        lock.lock()
        entriesByPort[policy.port] = Entry(matchingKey: key, fetchedAtMs: nowMs)
        lastFailureByPort.removeValue(forKey: policy.port)
        lock.unlock()
        return key
    }

    public func invalidate(port: UInt16? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let port {
            entriesByPort.removeValue(forKey: port)
            lastFailureByPort.removeValue(forKey: port)
        } else {
            entriesByPort.removeAll()
            lastFailureByPort.removeAll()
        }
    }
}

/// Fixed IPv4 loopback (`127.0.0.1`) HTTP/1.1 POST transport built on POSIX sockets.
/// Guarantees zero DNS lookup, zero proxy usage, zero HTTP redirect following, and bounded short timeouts.
public struct LoopbackHookHTTPClient: HookHTTPPosting, HookCapabilitiesFetching {
    private static let allowedEndpoints: Set<String> = ["/event", "/bubble", "/interaction"]

    public init() {}

    private enum LoopbackConnectResult {
        case connected(Int32)
        case timedOut
        case connectFailed
        case ioError
    }

    private func connectLoopbackSocket(
        port: UInt16,
        connectTimeoutSec: Double,
        totalDeadlineNs: UInt64
    ) -> LoopbackConnectResult {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { return .ioError }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.stride))

        // Non-blocking mode applies strictly to this private socket descriptor.
        let flags = Darwin.fcntl(sock, F_GETFL, 0)
        guard flags >= 0, Darwin.fcntl(sock, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(sock)
            return .ioError
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let connectTimeoutMs = Int32(max(50.0, connectTimeoutSec * 1_000.0))
        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.stride))
            }
        }

        if connectRC != 0 {
            if errno != EINPROGRESS {
                Darwin.close(sock)
                return .connectFailed
            }
            let connectDeadline = min(totalDeadlineNs, DispatchTime.now().uptimeNanoseconds &+ UInt64(connectTimeoutMs) * 1_000_000)
            guard waitForSocket(sock, events: Int16(POLLOUT), deadlineNs: connectDeadline) else {
                Darwin.close(sock)
                return .timedOut
            }
            var soError: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.stride)
            guard Darwin.getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &soLen) == 0, soError == 0 else {
                Darwin.close(sock)
                return .connectFailed
            }
        }
        return .connected(sock)
    }

    public func post(endpoint: String, body: Data, bearerToken: String, policy: HookTransportPolicy) -> HookHTTPResult {
        guard Self.allowedEndpoints.contains(endpoint) else {
            return .rejectedEndpoint
        }
        guard body.count <= StageProtocol.maxPayloadBytes else {
            return .payloadTooLarge
        }

        let totalDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(100.0, policy.requestTimeoutSec * 1_000.0)) * 1_000_000
        let sock: Int32
        switch connectLoopbackSocket(
            port: policy.port,
            connectTimeoutSec: min(policy.connectTimeoutSec, policy.requestTimeoutSec),
            totalDeadlineNs: totalDeadlineNs
        ) {
        case .connected(let fd):
            sock = fd
        case .timedOut:
            return .timedOut
        case .connectFailed:
            return .connectFailed
        case .ioError:
            return .ioError
        }
        defer { Darwin.close(sock) }

        let header = "POST \(endpoint) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(policy.port)\r\n"
            + "Content-Type: application/json\r\n"
            + "Authorization: Bearer \(bearerToken)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n"
            + "\r\n"

        var wire = Data(header.utf8)
        wire.append(body)

        guard sendAll(wire, on: sock, deadlineNs: totalDeadlineNs) else {
            return DispatchTime.now().uptimeNanoseconds >= totalDeadlineNs ? .timedOut : .ioError
        }

        guard let statusCode = readHTTPStatusCode(from: sock, deadlineNs: totalDeadlineNs) else {
            return DispatchTime.now().uptimeNanoseconds >= totalDeadlineNs ? .timedOut : .ioError
        }

        // Strict no-redirect policy: only 2xx succeeds; 3xx/4xx/5xx all fail.
        if (200...299).contains(statusCode) {
            return .delivered(statusCode: statusCode)
        }
        return .httpStatus(statusCode)
    }

    public func getCapabilities(bearerToken: String, policy: HookTransportPolicy) -> Data? {
        let shortTimeoutSec = min(policy.requestTimeoutSec, 0.25)
        let totalDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(50.0, shortTimeoutSec * 1_000.0)) * 1_000_000
        guard case .connected(let sock) = connectLoopbackSocket(
            port: policy.port,
            connectTimeoutSec: min(policy.connectTimeoutSec, shortTimeoutSec),
            totalDeadlineNs: totalDeadlineNs
        ) else {
            return nil
        }
        defer { Darwin.close(sock) }

        let header = "GET /adapters/capabilities HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(policy.port)\r\n"
            + "Authorization: Bearer \(bearerToken)\r\n"
            + "Connection: close\r\n"
            + "\r\n"
        guard sendAll(Data(header.utf8), on: sock, deadlineNs: totalDeadlineNs) else {
            return nil
        }
        return readHTTP200Body(from: sock, deadlineNs: totalDeadlineNs)
    }

    private func readHTTP200Body(from sock: Int32, deadlineNs: UInt64) -> Data? {
        var response = Data()
        var scratch = [UInt8](repeating: 0, count: 1024)
        let headerSep = Data("\r\n\r\n".utf8)
        let maxBytes = max(HookLimits.maxHTTPResponseBytes, 8192)

        while response.count < maxBytes {
            guard waitForSocket(sock, events: Int16(POLLIN), deadlineNs: deadlineNs) else {
                break
            }
            let n = scratch.withUnsafeMutableBufferPointer { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.recv(sock, base, ptr.count, 0)
            }
            if n > 0 {
                response.append(contentsOf: scratch[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                return nil
            }
        }

        guard let sepRange = response.range(of: headerSep) else { return nil }
        let headerText = String(decoding: response[..<sepRange.lowerBound], as: UTF8.self)
        guard let firstLine = headerText.split(separator: "\r\n", maxSplits: 1).first,
              parseStatusLine(String(firstLine)) == 200 else {
            return nil
        }
        return Data(response[sepRange.upperBound...])
    }

    private func waitForSocket(_ sock: Int32, events: Int16, deadlineNs: UInt64) -> Bool {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadlineNs else { return false }
            let remainingMs = Int32(min(Int64((deadlineNs - now + 999_999) / 1_000_000), Int64(Int32.max)))
            var pfd = pollfd(fd: sock, events: events, revents: 0)
            let rc = Darwin.poll(&pfd, 1, max(1, remainingMs))
            if rc > 0 {
                return true
            }
            if rc == 0 {
                return false
            }
            if errno != EINTR {
                return false
            }
        }
    }

    private func sendAll(_ data: Data, on sock: Int32, deadlineNs: UInt64) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(sock, base.advanced(by: offset), raw.count - offset, 0)
                if sent > 0 {
                    offset += sent
                } else if sent < 0 && errno == EINTR {
                    continue
                } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    guard waitForSocket(sock, events: Int16(POLLOUT), deadlineNs: deadlineNs) else {
                        return false
                    }
                } else {
                    return false
                }
            }
            return true
        }
    }

    private func readHTTPStatusCode(from sock: Int32, deadlineNs: UInt64) -> Int? {
        var response = Data()
        var scratch = [UInt8](repeating: 0, count: 512)
        let crlf = Data("\r\n".utf8)

        while response.count < HookLimits.maxHTTPResponseBytes {
            if let lineEnd = response.range(of: crlf) {
                let statusLine = String(decoding: response[..<lineEnd.lowerBound], as: UTF8.self)
                return parseStatusLine(statusLine)
            }
            guard waitForSocket(sock, events: Int16(POLLIN), deadlineNs: deadlineNs) else {
                return nil
            }
            let n = scratch.withUnsafeMutableBufferPointer { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.recv(sock, base, ptr.count, 0)
            }
            if n > 0 {
                response.append(contentsOf: scratch[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                return nil
            }
        }
        if let lineEnd = response.range(of: crlf) {
            return parseStatusLine(String(decoding: response[..<lineEnd.lowerBound], as: UTF8.self))
        }
        return parseStatusLine(String(decoding: response, as: UTF8.self))
    }

    private func parseStatusLine(_ line: String) -> Int? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), parts[1].count == 3,
              let code = Int(parts[1]), (100...599).contains(code) else {
            return nil
        }
        return code
    }
}

// MARK: - Transport Policy & Command Models

public struct HookTransportPolicy: Equatable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: UInt16
    public let tokenPath: URL
    public let connectTimeoutSec: Double
    public let requestTimeoutSec: Double

    public init(
        port: UInt16 = HookLimits.defaultPort,
        tokenPath: URL = AuthTokenManager.defaultFileURL,
        connectTimeoutSec: Double = HookLimits.defaultConnectTimeoutSec,
        requestTimeoutSec: Double = HookLimits.defaultRequestTimeoutSec
    ) {
        self.host = HookLimits.loopbackHost
        self.port = port
        self.tokenPath = tokenPath
        self.connectTimeoutSec = max(0.05, connectTimeoutSec.isFinite ? connectTimeoutSec : HookLimits.defaultConnectTimeoutSec)
        self.requestTimeoutSec = max(0.1, requestTimeoutSec.isFinite ? requestTimeoutSec : HookLimits.defaultRequestTimeoutSec)
    }

    public var description: String {
        "HookTransportPolicy(host: \(host), port: \(port), tokenPath: \(PathRedactor.redact(tokenPath.path)), connectTimeoutSec: \(connectTimeoutSec), requestTimeoutSec: \(requestTimeoutSec))"
    }

    public static func fromEnvironment(_ environment: [String: String]) -> (policy: HookTransportPolicy, portInvalid: Bool) {
        let tokenURL: URL
        if let rawTokenPath = environment["ORCA_PET_STAGE_TOKEN_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTokenPath.isEmpty {
            tokenURL = URL(fileURLWithPath: (rawTokenPath as NSString).expandingTildeInPath)
        } else {
            tokenURL = AuthTokenManager.defaultFileURL
        }

        switch resolvePort(environment: environment) {
        case .success(let port):
            return (HookTransportPolicy(port: port, tokenPath: tokenURL), false)
        case .failure:
            return (HookTransportPolicy(port: HookLimits.defaultPort, tokenPath: tokenURL), true)
        }
    }

    public static func resolvePort(environment: [String: String]) -> Result<UInt16, HookParseError> {
        guard let raw = environment["ORCA_PET_STAGE_PORT"] else {
            return .success(HookLimits.defaultPort)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 5,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
              let parsed = Int(trimmed),
              parsed >= 1,
              parsed <= 65_535 else {
            return .failure(.invalidPort)
        }
        return .success(UInt16(parsed))
    }
}

public struct HookOverrides: Equatable, Sendable, CustomStringConvertible {
    public var bot: String?
    public var displayName: String?
    public var source: String?
    public var state: AgentEventState?
    public var activity: BotActivityKind?
    public var tool: String?
    public var toolCount: Int?
    public var bigTask: Bool
    public var hostApp: String?
    public var hostBundle: String?
    public var cwdBasename: String?
    public var connectionId: String?
    public var parentSessionId: String?
    public var callId: String?
    public var eventId: String?
    public var occurredAtMs: Int64?
    public var seq: UInt64?
    public var sessionId: String?
    public var turnId: String?
    public var asyncAskTs: Double?
    public var outcome: String?
    public var message: String?
    public var summary: String?

    public init(
        bot: String? = nil,
        displayName: String? = nil,
        source: String? = nil,
        state: AgentEventState? = nil,
        activity: BotActivityKind? = nil,
        tool: String? = nil,
        toolCount: Int? = nil,
        bigTask: Bool = false,
        hostApp: String? = nil,
        hostBundle: String? = nil,
        cwdBasename: String? = nil,
        connectionId: String? = nil,
        parentSessionId: String? = nil,
        callId: String? = nil,
        eventId: String? = nil,
        occurredAtMs: Int64? = nil,
        seq: UInt64? = nil,
        sessionId: String? = nil,
        turnId: String? = nil,
        asyncAskTs: Double? = nil,
        outcome: String? = nil,
        message: String? = nil,
        summary: String? = nil
    ) {
        self.bot = bot
        self.displayName = displayName
        self.source = source
        self.state = state
        self.activity = activity
        self.tool = tool
        self.toolCount = toolCount
        self.bigTask = bigTask
        self.hostApp = hostApp
        self.hostBundle = hostBundle
        self.cwdBasename = cwdBasename
        self.connectionId = connectionId
        self.parentSessionId = parentSessionId
        self.callId = callId
        self.eventId = eventId
        self.occurredAtMs = occurredAtMs
        self.seq = seq
        self.sessionId = sessionId
        self.turnId = turnId
        self.asyncAskTs = asyncAskTs
        self.outcome = outcome
        self.message = message
        self.summary = BubbleLineSanitizer.sanitize(summary, maxLength: BubbleLineSanitizer.defaultMaxLength)
    }

    public var description: String {
        "HookOverrides(bot: \(bot ?? "nil"), state: \(state?.rawValue ?? "nil"), activity: \(activity?.rawValue ?? "nil"), bigTask: \(bigTask), hasHostBundle: \(hostBundle != nil), hasConnectionId: \(connectionId != nil), hasSessionId: \(sessionId != nil), hasCwdBasename: \(cwdBasename != nil), hasMessage: \(message != nil), hasSummary: \(summary != nil))"
    }
}

public struct HookInvocation: Equatable, Sendable, CustomStringConvertible {
    public let mode: HookToolMode
    public let event: String?
    public let codexArgJSON: Data?
    public let codexArgJSONTruncated: Bool
    public let overrides: HookOverrides
    public let transport: HookTransportPolicy
    public let transportPortInvalid: Bool

    public init(
        mode: HookToolMode,
        event: String? = nil,
        codexArgJSON: Data? = nil,
        codexArgJSONTruncated: Bool = false,
        overrides: HookOverrides = HookOverrides(),
        transport: HookTransportPolicy = HookTransportPolicy(),
        transportPortInvalid: Bool = false
    ) {
        self.mode = mode
        self.event = event
        self.codexArgJSON = codexArgJSON
        self.codexArgJSONTruncated = codexArgJSONTruncated
        self.overrides = overrides
        self.transport = transport
        self.transportPortInvalid = transportPortInvalid
    }

    public var description: String {
        "HookInvocation(mode: \(mode.rawValue), event: \(event ?? "nil"), argJSONBytes: \(codexArgJSON?.count ?? 0), argJSONTruncated: \(codexArgJSONTruncated), portInvalid: \(transportPortInvalid))"
    }
}

public struct LegacyEventArgs: Equatable, Sendable, CustomStringConvertible {
    public let bot: String
    public let state: AgentEventState
    public let overrides: HookOverrides
    public let bestEffort: Bool
    public let transport: HookTransportPolicy

    public init(
        bot: String,
        state: AgentEventState,
        overrides: HookOverrides = HookOverrides(),
        bestEffort: Bool = false,
        transport: HookTransportPolicy = HookTransportPolicy()
    ) {
        self.bot = bot
        self.state = state
        self.overrides = overrides
        self.bestEffort = bestEffort
        self.transport = transport
    }

    public var description: String {
        "LegacyEventArgs(bot: \(bot), state: \(state.rawValue), bestEffort: \(bestEffort), hasMessage: \(overrides.message != nil))"
    }
}

public struct LegacyBubbleArgs: Equatable, Sendable, CustomStringConvertible {
    public let bot: String
    public let displayName: String?
    public let source: String
    public let text: String
    public let durationSec: Double?
    public let bestEffort: Bool
    public let transport: HookTransportPolicy

    public init(
        bot: String,
        displayName: String? = nil,
        source: String,
        text: String,
        durationSec: Double? = nil,
        bestEffort: Bool = false,
        transport: HookTransportPolicy = HookTransportPolicy()
    ) {
        self.bot = bot
        self.displayName = displayName
        self.source = source
        self.text = text
        self.durationSec = durationSec
        self.bestEffort = bestEffort
        self.transport = transport
    }

    public var description: String {
        "LegacyBubbleArgs(bot: \(bot), textLength: \(text.count), durationSec: \(durationSec.map { String($0) } ?? "nil"), bestEffort: \(bestEffort))"
    }
}

public struct LegacyHandoffArgs: Equatable, Sendable, CustomStringConvertible {
    public let fromBot: String
    public let toBot: String
    public let kind: BotInteractionKind
    public let summary: String?
    public let source: String
    public let durationSec: Double?
    public let bestEffort: Bool
    public let transport: HookTransportPolicy

    public init(
        fromBot: String,
        toBot: String,
        kind: BotInteractionKind,
        summary: String? = nil,
        source: String,
        durationSec: Double? = nil,
        bestEffort: Bool = false,
        transport: HookTransportPolicy = HookTransportPolicy()
    ) {
        self.fromBot = fromBot
        self.toBot = toBot
        self.kind = kind
        self.summary = summary
        self.source = source
        self.durationSec = durationSec
        self.bestEffort = bestEffort
        self.transport = transport
    }

    public var description: String {
        "LegacyHandoffArgs(fromBot: \(fromBot), toBot: \(toBot), kind: \(kind.rawValue), hasSummary: \(summary != nil), bestEffort: \(bestEffort))"
    }
}

public enum StageHelperCommand: Equatable, Sendable, CustomStringConvertible {
    case help
    case hook(HookInvocation)
    case event(LegacyEventArgs)
    case bubble(LegacyBubbleArgs)
    case handoff(LegacyHandoffArgs)
    case say(AgentSayArgs)

    public var description: String {
        switch self {
        case .help: return "StageHelperCommand.help"
        case .hook(let inv): return "StageHelperCommand.hook(\(inv))"
        case .event(let args): return "StageHelperCommand.event(\(args))"
        case .bubble(let args): return "StageHelperCommand.bubble(\(args))"
        case .handoff(let args): return "StageHelperCommand.handoff(\(args))"
        case .say(let args): return "StageHelperCommand.say(\(args))"
        }
    }
}

// MARK: - CLI Errors (Non-Sensitive Static Messages)

public enum HookParseError: Error, Equatable, Sendable {
    case invalidPort
    case unknownOption
    case missingOptionValue
    case missingBot
    case missingStateOrBubble
    case invalidState
    case invalidHandoff
    case invalidBubble
    case invalidSayText

    public var exitCode: Int32 { 2 }

    public var message: String {
        switch self {
        case .invalidPort:
            return "invalid ORCA_PET_STAGE_PORT (expected integer 1..65535)"
        case .unknownOption:
            return "unknown option (use --help for usage)"
        case .missingOptionValue:
            return "missing value for option (use --help for usage)"
        case .missingBot:
            return "--bot is required"
        case .missingStateOrBubble:
            return "--state or --bubble is required"
        case .invalidState:
            return "invalid state (expected working, waiting, blocked, asking, done, failed, or idle)"
        case .invalidHandoff:
            return "--handoff requires two distinct non-empty bot IDs"
        case .invalidBubble:
            return "--bubble requires non-empty text"
        case .invalidSayText:
            return "--text requires a non-empty persona line"
        }
    }
}

// MARK: - Legacy-Compatible CLI Argument Parser

public enum HookAdapterParser {
    private static let valueOptions: Set<String> = [
        "--bot",
        "--display-name",
        "--source",
        "--state",
        "--activity",
        "--tool",
        "--tool-count",
        "--host-app",
        "--host-bundle",
        "--cwd",
        "--cwd-basename",
        "--connection-id",
        "--parent-session-id",
        "--call-id",
        "--event-id",
        "--occurred-at-ms",
        "--seq",
        "--session-id",
        "--turn-id",
        "--async-ask-ts",
        "--outcome",
        "--summary",
        "--line",
        "--message",
        "--bubble",
        "--duration"
    ]

    public static let usageText: String = """
    Usage:
      StageHelper --bot <id> --state <working|waiting|blocked|asking|done|failed|idle> [options]
      StageHelper --bot <id> --bubble <text> [--duration <sec>] [--source <name>]
      StageHelper --handoff <fromBot> <toBot> [kind] [summary]
      StageHelper <bot> <working|waiting|asking|done|failed|idle|bubble> [message]
      StageHelper --codex-notify ['<codex-json-arg>' | <state>] [--connection-id <id>]
      StageHelper --claude-hook [working|waiting|asking|done|failed] [--connection-id <id>]
      StageHelper --antigravity-hook [PreInvocation|PostToolUse|Stop] [--connection-id <id>]
      StageHelper --cursor-hook [event] [--connection-id <id>]
      StageHelper --gemini-hook [event] [--connection-id <id>]
      StageHelper --dsh-hook [event] [--connection-id <id>]
      StageHelper --opencode-hook [event] [--connection-id <id>]
      StageHelper say --text '<persona line>' [--bot <id>] [--session <id>] [--turn <id>] [--tool <name>]
      StageHelper mcp

    Options:
      --bot <id>                 Target pet/bot slug (namespaced only when source is orca)
      --display-name <name>      Optional display label (max 48 chars)
      --source <name>            Event source tag
      --state <state>            working | waiting | blocked | asking | done | failed | idle
      --activity <kind>          thinking | reading | coding | running | running_cmd | searching | compacting | asking | proud
      --tool <name>              Optional tool name for activity classification
      --tool-count <n>           Optional explicit cumulative tool count
      --big-task                 Explicitly mark completed turn as big_task
      --host-app <id>            Legacy host hint (kept only if valid reverse-DNS bundle ID)
      --host-bundle <bundle-id>  Optional reverse-DNS macOS host bundle ID
      --cwd <path>               Optional working directory (prefix discarded; basename only)
      --cwd-basename <name>      Optional validated directory basename
      --connection-id <id>       Optional integration generation ID for handshake verification
      --parent-session-id <id>   Optional parent session ID
      --call-id <id>             Optional opaque tool call ID
      --event-id <id>            Optional upstream event ID
      --occurred-at-ms <ms>      Optional upstream Unix epoch timestamp in milliseconds
      --seq <n>                  Optional upstream monotonic sequence number
      --session-id <id>          Optional session identifier
      --turn-id <id>             Optional turn identifier
      --async-ask-ts <epoch>     Legacy compatibility flag
      --outcome <outcome>        success | failure | cancellation
      --summary <text>           Optional sanitized bubble summary line (alias: --line, max 40 chars)
      --line <text>              Alias for --summary
      --message <text>           Legacy CLI flag (omitted from v2 POST /event payloads)
      --bubble <text>            Send a standalone bubble via POST /bubble
      --duration <sec>           Bubble or interaction duration in seconds
      --handoff <from> <to> [kind] [summary]
                                 Send a cross-bot interaction via POST /interaction
      say --text <text>          Send an agent persona bubble via POST /event (bubble_source=agent_say)
      mcp                        Run the built-in stdio MCP server exposing the `stage_say` tool
      --quiet, --best-effort     Exit 0 on runtime delivery failures
      -h, --help                 Show this help

    """

    /// Pre-scans argv safely (skipping values of known value-taking options) so fail-open hook modes
    /// can emit the right host stdout JSON even if an env var or flag is malformed.
    public static func detectFailOpenHookMode(arguments: [String]) -> (mode: HookToolMode, event: String?)? {
        var i = 0
        while i < arguments.count {
            let token = arguments[i]
            if token == "--" {
                break
            }
            if let mode = HookToolMode(cliFlag: token) {
                var event: String? = nil
                if i + 1 < arguments.count && !arguments[i + 1].hasPrefix("--") {
                    if mode != .codex && mode != .claude {
                        event = HookTextSanitizer.sanitizeLabel(arguments[i + 1], limit: HookLimits.maxEventNameLength)
                    }
                }
                return (mode, event)
            }
            if valueOptions.contains(token) {
                i += 2
                continue
            }
            if token == "--handoff" {
                i += 3
                if i < arguments.count && !arguments[i].hasPrefix("--") { i += 1 }
                if i < arguments.count && !arguments[i].hasPrefix("--") { i += 1 }
                continue
            }
            i += 1
        }
        return nil
    }

    public static func parse(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Result<StageHelperCommand, HookParseError> {
        let envTransport = HookTransportPolicy.fromEnvironment(environment)
        let isHookInvocation = detectFailOpenHookMode(arguments: arguments) != nil
        let currentHome = environment["HOME"]

        var botRaw: String? = nil
        var displayName: String? = nil
        var sourceRaw: String? = nil
        var stateRaw: String? = nil
        var activityRaw: String? = nil
        var tool: String? = nil
        var toolCount: Int? = nil
        var bigTask = false
        var hostApp: String? = nil
        var hostBundle: String? = nil
        var cwdBasename: String? = nil
        var connectionId: String? = nil
        var parentSessionId: String? = nil
        var callId: String? = nil
        var eventId: String? = nil
        var occurredAtMs: Int64? = nil
        var seq: UInt64? = nil
        var sessionId: String? = nil
        var turnId: String? = nil
        var asyncAskTs: Double? = nil
        var outcome: String? = nil
        var message: String? = nil
        var summary: String? = nil
        var bubbleRaw: String? = nil
        var durationSec: Double? = nil
        var handoffMode = false
        var handoffFromRaw: String? = nil
        var handoffToRaw: String? = nil
        var handoffKindRaw = "handoff"
        var handoffSummaryRaw: String? = nil
        var hookMode: HookToolMode? = nil
        var hookEvent: String? = nil
        var codexArgJSON: Data? = nil
        var codexArgJSONTruncated = false
        var bestEffort = false

        var i = 0
        var endOfOptions = false

        func takeValue(after flagIndex: Int) -> String? {
            let next = flagIndex + 1
            guard next < arguments.count else { return nil }
            return arguments[next]
        }

        while i < arguments.count {
            let arg = arguments[i]

            if !endOfOptions && arg == "--" {
                endOfOptions = true
                i += 1
                continue
            }

            if !endOfOptions {
                switch arg {
                case "-h", "--help":
                    return .success(.help)
                case "--quiet", "--best-effort":
                    bestEffort = true
                    i += 1
                    continue
                case "--big-task":
                    bigTask = true
                    i += 1
                    continue
                case "--bot":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    botRaw = val
                    i += 2
                    continue
                case "--display-name":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    displayName = HookTextSanitizer.sanitizeDisplayName(val)
                    i += 2
                    continue
                case "--source":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    sourceRaw = val
                    i += 2
                    continue
                case "--state":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    stateRaw = val
                    i += 2
                    continue
                case "--activity":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    activityRaw = val
                    i += 2
                    continue
                case "--tool":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    tool = HookTextSanitizer.sanitizeLabel(val, limit: HookLimits.maxIdentifierLength)
                    i += 2
                    continue
                case "--tool-count":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    if let parsed = Int(val.trimmingCharacters(in: .whitespacesAndNewlines)), parsed >= 0 {
                        toolCount = parsed
                    }
                    i += 2
                    continue
                case "--host-app":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    hostApp = HookTextSanitizer.sanitizeLabel(val, limit: HookLimits.maxBundleIdLength)
                    if hostBundle == nil {
                        hostBundle = HookTextSanitizer.validateBundleIdentifier(val)
                    }
                    i += 2
                    continue
                case "--host-bundle":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    hostBundle = HookTextSanitizer.validateBundleIdentifier(val)
                    i += 2
                    continue
                case "--cwd":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    cwdBasename = HookTextSanitizer.extractBasename(fromPath: val, currentHome: currentHome)
                    i += 2
                    continue
                case "--cwd-basename":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    cwdBasename = HookTextSanitizer.validateBasename(val)
                    i += 2
                    continue
                case "--connection-id":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    connectionId = HookTextSanitizer.sanitizeIdentifier(val)
                    i += 2
                    continue
                case "--parent-session-id":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    parentSessionId = HookTextSanitizer.sanitizeParentSessionId(val)
                    i += 2
                    continue
                case "--call-id":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    callId = HookTextSanitizer.sanitizeIdentifier(val)
                    i += 2
                    continue
                case "--event-id":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    eventId = HookTextSanitizer.validateEventId(val)
                    i += 2
                    continue
                case "--occurred-at-ms":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    if let parsed = Int64(val.trimmingCharacters(in: .whitespacesAndNewlines)),
                       parsed > 0,
                       UInt64(parsed) <= StageProtocol.maxSafeJSONInteger {
                        occurredAtMs = parsed
                    }
                    i += 2
                    continue
                case "--seq":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    if let parsed = UInt64(val.trimmingCharacters(in: .whitespacesAndNewlines)),
                       parsed <= StageProtocol.maxSafeJSONInteger {
                        seq = parsed
                    }
                    i += 2
                    continue
                case "--session-id":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    sessionId = HookTextSanitizer.sanitizeIdentifier(val)
                    i += 2
                    continue
                case "--turn-id":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    turnId = HookTextSanitizer.sanitizeIdentifier(val)
                    i += 2
                    continue
                case "--async-ask-ts":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    if let parsed = Double(val.trimmingCharacters(in: .whitespacesAndNewlines)), parsed.isFinite {
                        asyncAskTs = parsed
                    }
                    i += 2
                    continue
                case "--outcome":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    outcome = HookTextSanitizer.sanitizeLabel(val, limit: 48)
                    i += 2
                    continue
                case "--summary", "--line":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    summary = BubbleLineSanitizer.sanitize(val, maxLength: BubbleLineSanitizer.defaultMaxLength)
                    i += 2
                    continue
                case "--message":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    let cleaned = HookTextSanitizer.sanitizeLine(val, limit: HookLimits.maxMessageLength)
                    message = cleaned.isEmpty ? nil : cleaned
                    i += 2
                    continue
                case "--bubble":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    bubbleRaw = val
                    i += 2
                    continue
                case "--duration":
                    guard let val = takeValue(after: i) else {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.missingOptionValue)
                    }
                    if let parsed = Double(val.trimmingCharacters(in: .whitespacesAndNewlines)), parsed.isFinite, parsed >= 0 {
                        durationSec = parsed
                    }
                    i += 2
                    continue
                case "--handoff":
                    if i + 2 >= arguments.count {
                        if isHookInvocation { i += 1; continue }
                        return .failure(.invalidHandoff)
                    }
                    handoffMode = true
                    handoffFromRaw = arguments[i + 1]
                    handoffToRaw = arguments[i + 2]
                    i += 3
                    if i < arguments.count && !arguments[i].hasPrefix("--") {
                        handoffKindRaw = arguments[i]
                        i += 1
                    }
                    if i < arguments.count && !arguments[i].hasPrefix("--") {
                        handoffSummaryRaw = arguments[i]
                        i += 1
                    }
                    continue
                default:
                    if let mode = HookToolMode(cliFlag: arg) {
                        hookMode = mode
                        bestEffort = true
                        i += 1
                        if i < arguments.count && !arguments[i].hasPrefix("--") {
                            let nextArg = arguments[i]
                            switch mode {
                            case .codex:
                                if parseKnownLegacyState(nextArg) != nil {
                                    stateRaw = nextArg
                                } else {
                                    let utf8 = Data(nextArg.utf8)
                                    if utf8.count > HookLimits.maxArgJSONBytes {
                                        codexArgJSON = nil
                                        codexArgJSONTruncated = true
                                    } else {
                                        codexArgJSON = utf8
                                        codexArgJSONTruncated = false
                                    }
                                }
                            case .claude:
                                stateRaw = nextArg
                            case .antigravity, .cursor, .gemini, .dsh, .opencode:
                                hookEvent = HookTextSanitizer.sanitizeLabel(nextArg, limit: HookLimits.maxEventNameLength)
                            }
                            i += 1
                        }
                        continue
                    }
                    if arg.hasPrefix("-") {
                        if isHookInvocation {
                            i += 1
                            continue
                        }
                        return .failure(.unknownOption)
                    }
                }
            }

            // Legacy positional arguments: <bot> <state|bubble> [message|text]
            if botRaw == nil {
                botRaw = arg
            } else if stateRaw == nil && bubbleRaw == nil {
                if arg == "bubble" {
                    if i + 1 < arguments.count {
                        bubbleRaw = arguments[i + 1]
                        i += 1
                    } else {
                        bubbleRaw = ""
                    }
                } else {
                    stateRaw = arg
                }
            } else if message == nil && bubbleRaw == nil {
                let cleaned = HookTextSanitizer.sanitizeLine(arg, limit: HookLimits.maxMessageLength)
                message = cleaned.isEmpty ? nil : cleaned
            }
            i += 1
        }

        let overrides = HookOverrides(
            bot: BotIdNormalizer.normalize(botRaw),
            displayName: displayName,
            source: sourceRaw.map { PetEventOrigin.sanitizeSourceLabel($0, fallback: "") }.flatMap { $0.isEmpty ? nil : $0 },
            state: AgentEventState(fuzzy: stateRaw),
            activity: BotActivityKind(fuzzy: activityRaw),
            tool: tool,
            toolCount: toolCount,
            bigTask: bigTask,
            hostApp: hostApp,
            hostBundle: hostBundle,
            cwdBasename: cwdBasename,
            connectionId: connectionId,
            parentSessionId: parentSessionId,
            callId: callId,
            eventId: eventId,
            occurredAtMs: occurredAtMs,
            seq: seq,
            sessionId: sessionId,
            turnId: turnId,
            asyncAskTs: asyncAskTs,
            outcome: outcome,
            message: message,
            summary: summary
        )

        if let hookMode {
            return .success(.hook(HookInvocation(
                mode: hookMode,
                event: hookEvent,
                codexArgJSON: codexArgJSON,
                codexArgJSONTruncated: codexArgJSONTruncated,
                overrides: overrides,
                transport: envTransport.policy,
                transportPortInvalid: envTransport.portInvalid
            )))
        }

        if envTransport.portInvalid {
            return .failure(.invalidPort)
        }

        if handoffMode {
            guard let fromBot = BotIdNormalizer.normalizeInteractionEndpoint(handoffFromRaw),
                  let toBot = BotIdNormalizer.normalizeInteractionEndpoint(handoffToRaw),
                  !BotIdNormalizer.areEquivalentInteractionEndpoints(fromBot, toBot) else {
                return .failure(.invalidHandoff)
            }
            let kind = BotInteractionKind(fuzzy: handoffKindRaw) ?? .handoff
            let summary = handoffSummaryRaw.flatMap { raw -> String? in
                let clean = HookTextSanitizer.sanitizeLine(raw, limit: HookLimits.maxMessageLength)
                return clean.isEmpty ? nil : clean
            }
            let defaultSource = (fromBot.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix)
                || toBot.hasPrefix(HarnessIdNormalizer.orcaEntityPrefix))
                ? HarnessID.orca.rawValue
                : fromBot
            let source = PetEventOrigin.sanitizeSourceLabel(sourceRaw, fallback: defaultSource)
            return .success(.handoff(LegacyHandoffArgs(
                fromBot: fromBot,
                toBot: toBot,
                kind: kind,
                summary: summary,
                source: source,
                durationSec: durationSec,
                bestEffort: bestEffort,
                transport: envTransport.policy
            )))
        }

        guard let bot = BotIdNormalizer.normalize(botRaw) else {
            return .failure(.missingBot)
        }
        let source = PetEventOrigin.sanitizeSourceLabel(sourceRaw, fallback: bot)

        if let bubbleRaw {
            let text = HookTextSanitizer.sanitizeLine(bubbleRaw, limit: HookLimits.maxBubbleLength)
            guard !text.isEmpty else {
                return .failure(.invalidBubble)
            }
            return .success(.bubble(LegacyBubbleArgs(
                bot: bot,
                displayName: displayName,
                source: source,
                text: text,
                durationSec: durationSec,
                bestEffort: bestEffort,
                transport: envTransport.policy
            )))
        }

        guard let stateRaw, !stateRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.missingStateOrBubble)
        }
        guard let state = AgentEventState(fuzzy: stateRaw) else {
            return .failure(.invalidState)
        }

        var eventOverrides = overrides
        eventOverrides.bot = bot
        eventOverrides.source = source
        eventOverrides.state = state
        return .success(.event(LegacyEventArgs(
            bot: bot,
            state: state,
            overrides: eventOverrides,
            bestEffort: bestEffort,
            transport: envTransport.policy
        )))
    }

    private static func parseKnownLegacyState(_ raw: String) -> AgentEventState? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "working", "waiting", "blocked", "asking", "done", "failed", "idle":
            return AgentEventState(fuzzy: raw)
        default:
            return nil
        }
    }
}

// MARK: - Dispatch Seam, Production Loopback Dispatcher & Stateless Helper Runtime

public enum HookDispatchOutcome: Equatable, Sendable {
    case skippedNotConfigured
    case delivered
    case failedFailOpen
    case failedStrict(code: Int32, message: String)
}

public struct HookDispatchContext: Equatable, Sendable {
    public let transport: HookTransportPolicy
    public let stdin: HookStdinReadResult?
    public let detectedEvent: String?
    public let environment: [String: String]

    public init(
        transport: HookTransportPolicy,
        stdin: HookStdinReadResult? = nil,
        detectedEvent: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.transport = transport
        self.stdin = stdin
        self.detectedEvent = detectedEvent
        self.environment = environment
    }
}

public protocol HookEventDispatching: Sendable {
    func dispatch(command: StageHelperCommand, context: HookDispatchContext) -> HookDispatchOutcome
}

/// Optional no-op dispatcher retained for isolated unit tests and compatibility.
public struct NoOpHookDispatcher: HookEventDispatching {
    public init() {}

    public func dispatch(command: StageHelperCommand, context: HookDispatchContext) -> HookDispatchOutcome {
        .skippedNotConfigured
    }
}

/// Production dispatcher: normalizes events to v2 wire format, reads auth token securely,
/// extracts safe local host metadata, and delivers over fixed IPv4 loopback Bearer HTTP.
public struct LoopbackHookDispatcher: HookEventDispatching {
    private let httpClient: HookHTTPPosting
    private let processProvider: HookProcessProviding
    private let nowMsProvider: @Sendable () -> Int64
    private let capabilitiesCache: AdapterCapabilitiesCache?

    public init(
        httpClient: HookHTTPPosting = LoopbackHookHTTPClient(),
        processProvider: HookProcessProviding = DarwinProcessProvider(),
        nowMsProvider: @escaping @Sendable () -> Int64 = { HookEventNormalizer.currentEpochMs() },
        capabilitiesCache: AdapterCapabilitiesCache? = AdapterCapabilitiesCache()
    ) {
        self.httpClient = httpClient
        self.processProvider = processProvider
        self.nowMsProvider = nowMsProvider
        self.capabilitiesCache = capabilitiesCache
    }

    public func dispatch(command: StageHelperCommand, context: HookDispatchContext) -> HookDispatchOutcome {
        switch command {
        case .help:
            return .delivered

        case .hook(let invocation):
            if let stdin = context.stdin, stdin.truncated || stdin.readError {
                return .failedFailOpen
            }
            if invocation.mode == .codex && invocation.codexArgJSONTruncated {
                return .failedFailOpen
            }
            let rawData = (invocation.mode == .codex && invocation.codexArgJSON != nil)
                ? invocation.codexArgJSON
                : context.stdin?.data
            let host = HookHostMetadataResolver.resolve(
                overrideBundle: invocation.overrides.hostBundle,
                environment: context.environment,
                processProvider: processProvider
            )
            let nowMs = nowMsProvider()
            guard let rawEvent = HookEventNormalizer.normalizeHook(
                invocation: invocation,
                rawJSON: rawData,
                hostMetadata: host,
                nowMs: nowMs,
                currentHome: context.environment["HOME"],
                environment: context.environment
            ) else {
                return .failedFailOpen
            }
            guard case .ok(let token) = HookTokenReader.read(from: context.transport.tokenPath) else {
                return .failedFailOpen
            }

            // shortcut: corroboration probe opt-in while certifiedOverlapProviders is empty, enable automatically once a provider fixture is certified
            let eventToSend: Event
            var postPolicy = context.transport
            if Self.isCorroborationEnabled(environment: context.environment),
               let sessionId = rawEvent.sessionId,
               !sessionId.isEmpty,
               let cache = capabilitiesCache,
               let fetcher = httpClient as? HookCapabilitiesFetching {
                let startNs = DispatchTime.now().uptimeNanoseconds
                let totalBudgetNs = UInt64(max(100.0, context.transport.requestTimeoutSec * 1_000.0)) * 1_000_000
                let totalDeadlineNs = startNs &+ totalBudgetNs
                let capBudgetSec = max(0.1, min(0.25, context.transport.requestTimeoutSec * 0.4))
                let capPolicy = HookTransportPolicy(
                    port: context.transport.port,
                    tokenPath: context.transport.tokenPath,
                    connectTimeoutSec: min(context.transport.connectTimeoutSec, capBudgetSec),
                    requestTimeoutSec: capBudgetSec
                )
                let matchingKey = cache.matchingKey(
                    fetcher: fetcher,
                    bearerToken: token,
                    policy: capPolicy,
                    nowMs: nowMs
                )
                let afterCapNs = DispatchTime.now().uptimeNanoseconds
                let remainingSec = totalDeadlineNs > afterCapNs
                    ? Double(totalDeadlineNs - afterCapNs) / 1_000_000_000.0
                    : 0.1
                let postTimeoutSec = max(0.1, remainingSec)
                postPolicy = HookTransportPolicy(
                    port: context.transport.port,
                    tokenPath: context.transport.tokenPath,
                    connectTimeoutSec: min(context.transport.connectTimeoutSec, postTimeoutSec),
                    requestTimeoutSec: postTimeoutSec
                )
                if let matchingKey {
                    let digest = AdapterTupleDigest.providerSessionDigest(
                        matchingKey: matchingKey,
                        provider: rawEvent.harness.rawValue,
                        rawProviderSessionId: sessionId
                    )
                    eventToSend = Event(
                        v: rawEvent.v,
                        type: rawEvent.type,
                        source: rawEvent.source,
                        harness: rawEvent.harness,
                        eventId: rawEvent.eventId,
                        occurredAtMs: rawEvent.occurredAtMs,
                        state: rawEvent.state,
                        sessionId: rawEvent.sessionId,
                        turnId: rawEvent.turnId,
                        seq: rawEvent.seq,
                        activity: rawEvent.activity,
                        cwdBasename: rawEvent.cwdBasename,
                        hostBundle: rawEvent.hostBundle,
                        hostPid: rawEvent.hostPid,
                        hostStartedAt: rawEvent.hostStartedAt,
                        connectionId: rawEvent.connectionId,
                        callId: rawEvent.callId,
                        parentSessionId: rawEvent.parentSessionId,
                        bot: rawEvent.bot,
                        displayName: rawEvent.displayName,
                        outcome: rawEvent.outcome,
                        toolCount: rawEvent.toolCount,
                        bigTask: rawEvent.bigTask,
                        summary: rawEvent.summary,
                        bubbleSource: rawEvent.bubbleSource,
                        providerSessionDigest: digest,
                        adapterProvider: nil
                    )
                } else {
                    eventToSend = rawEvent
                }
            } else {
                eventToSend = rawEvent
            }

            guard let payload = HookEventNormalizer.encodeEvent(eventToSend) else {
                return .failedFailOpen
            }
            let result = httpClient.post(endpoint: "/event", body: payload, bearerToken: token, policy: postPolicy)
            if case .delivered = result {
                return .delivered
            }
            return .failedFailOpen

        case .event(let args):
            let host = HookHostMetadataResolver.resolve(
                overrideBundle: args.overrides.hostBundle,
                environment: context.environment,
                processProvider: processProvider
            )
            guard let event = HookEventNormalizer.normalizeLegacyEvent(
                args: args,
                hostMetadata: host,
                nowMs: nowMsProvider(),
                environment: context.environment
            ), let payload = HookEventNormalizer.encodeEvent(event) else {
                return args.bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "failed to encode event payload")
            }
            return postAuthenticated(
                endpoint: "/event",
                payload: payload,
                tokenPath: context.transport.tokenPath,
                policy: context.transport,
                bestEffort: args.bestEffort
            )

        case .bubble(let args):
            var body: [String: Any] = [
                "bot": args.bot,
                "source": args.source,
                "text": args.text,
                "summon": true
            ]
            if let displayName = args.displayName {
                body["displayName"] = displayName
            }
            if let durationSec = args.durationSec {
                body["durationSec"] = durationSec
            }
            guard let payload = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
                  payload.count <= StageProtocol.maxPayloadBytes else {
                return args.bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "failed to encode bubble payload")
            }
            return postAuthenticated(
                endpoint: "/bubble",
                payload: payload,
                tokenPath: context.transport.tokenPath,
                policy: context.transport,
                bestEffort: args.bestEffort
            )

        case .handoff(let args):
            var body: [String: Any] = [
                "fromBot": args.fromBot,
                "toBot": args.toBot,
                "kind": args.kind.rawValue,
                "source": args.source
            ]
            if let summary = args.summary {
                body["summary"] = summary
            }
            if let durationSec = args.durationSec {
                body["durationSec"] = durationSec
            }
            guard let payload = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
                  payload.count <= StageProtocol.maxPayloadBytes else {
                return args.bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "failed to encode interaction payload")
            }
            return postAuthenticated(
                endpoint: "/interaction",
                payload: payload,
                tokenPath: context.transport.tokenPath,
                policy: context.transport,
                bestEffort: args.bestEffort
            )

        case .say(let args):
            guard let payload = AgentSayPayloadBuilder.encodeEventPayload(
                args: args,
                environment: context.environment,
                nowMs: nowMsProvider()
            ) else {
                return args.bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "failed to encode agent say payload")
            }
            return postAuthenticated(
                endpoint: "/event",
                payload: payload,
                tokenPath: context.transport.tokenPath,
                policy: context.transport,
                bestEffort: args.bestEffort
            )
        }
    }

    public static let adapterCorroborationEnvKey = "ORCA_PET_STAGE_ENABLE_ADAPTER_CORROBORATION"

    public static func isCorroborationEnabled(environment: [String: String]) -> Bool {
        guard let raw = environment[adapterCorroborationEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return raw == "1" || raw == "true"
    }

    private func postAuthenticated(
        endpoint: String,
        payload: Data,
        tokenPath: URL,
        policy: HookTransportPolicy,
        bestEffort: Bool
    ) -> HookDispatchOutcome {
        let tokenResult = HookTokenReader.read(from: tokenPath)
        guard case .ok(let token) = tokenResult else {
            if bestEffort { return .failedFailOpen }
            switch tokenResult {
            case .missing:
                return .failedStrict(code: 1, message: "auth token not found")
            case .insecurePermissions:
                return .failedStrict(code: 1, message: "auth token permissions are insecure (expected 0600)")
            case .invalidFormat:
                return .failedStrict(code: 1, message: "auth token format is invalid")
            case .unreadable, .ok:
                return .failedStrict(code: 1, message: "auth token could not be read")
            }
        }

        let httpResult = httpClient.post(endpoint: endpoint, body: payload, bearerToken: token, policy: policy)
        switch httpResult {
        case .delivered:
            return .delivered
        case .rejectedEndpoint:
            return bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "rejected target endpoint")
        case .payloadTooLarge:
            return bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "payload exceeds maximum size")
        case .httpStatus(let code):
            return bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "stage server returned HTTP \(code)")
        case .connectFailed:
            return bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "stage server connection failed")
        case .timedOut:
            return bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "stage server request timed out")
        case .ioError:
            return bestEffort ? .failedFailOpen : .failedStrict(code: 1, message: "stage server transport error")
        }
    }
}

public struct HookExecutionResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String?
    public let stderr: String?

    public init(exitCode: Int32, stdout: String? = nil, stderr: String? = nil) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum StageHelperRuntime {
    public static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        stdinPolicy: HookStdinPolicy = .default,
        readStdin: (HookStdinPolicy) -> HookStdinReadResult = { HookStdinReader.readStandardInput(policy: $0) },
        dispatcher: HookEventDispatching = LoopbackHookDispatcher()
    ) -> HookExecutionResult {
        if arguments.first == "say" {
            return runSay(
                arguments: Array(arguments.dropFirst()),
                environment: environment,
                dispatcher: dispatcher
            )
        }
        switch HookAdapterParser.parse(arguments: arguments, environment: environment) {
        case .failure(let error):
            if let failOpen = HookAdapterParser.detectFailOpenHookMode(arguments: arguments) {
                let out = failOpen.mode.fallbackStdoutJSON(argvEvent: failOpen.event).map { $0 + "\n" }
                return HookExecutionResult(exitCode: 0, stdout: out, stderr: nil)
            }
            return HookExecutionResult(exitCode: error.exitCode, stdout: nil, stderr: "ERROR: \(error.message)\n")

        case .success(.help):
            return HookExecutionResult(exitCode: 0, stdout: HookAdapterParser.usageText, stderr: nil)

        case .success(.hook(let invocation)):
            let stdinResult: HookStdinReadResult?
            let inspectData: Data?
            if invocation.mode == .codex && invocation.codexArgJSON != nil {
                stdinResult = nil
                inspectData = invocation.codexArgJSON
            } else if invocation.mode == .codex && invocation.codexArgJSONTruncated {
                stdinResult = nil
                inspectData = nil
            } else {
                let read = readStdin(stdinPolicy)
                stdinResult = read
                inspectData = (read.truncated || read.readError) ? nil : read.data
            }

            let detectedEvent = inspectData.flatMap {
                HookJSONInspector.peekEventName(from: $0, maxBytes: stdinPolicy.maxBytes, maxDepth: HookLimits.maxJSONDepth)
            }
            let stdoutLine = invocation.mode.stdoutJSON(argvEvent: invocation.event, stdinEvent: detectedEvent)
            let stdout = stdoutLine.map { $0 + "\n" }

            if !invocation.transportPortInvalid {
                let context = HookDispatchContext(
                    transport: invocation.transport,
                    stdin: stdinResult,
                    detectedEvent: detectedEvent,
                    environment: environment
                )
                _ = dispatcher.dispatch(command: .hook(invocation), context: context)
            }

            // Hook modes strictly fail open: exit 0, tool-specific stdout JSON, zero stderr.
            return HookExecutionResult(exitCode: 0, stdout: stdout, stderr: nil)

        case .success(let command):
            let transport: HookTransportPolicy
            let bestEffort: Bool
            switch command {
            case .event(let args):
                transport = args.transport
                bestEffort = args.bestEffort
            case .bubble(let args):
                transport = args.transport
                bestEffort = args.bestEffort
            case .handoff(let args):
                transport = args.transport
                bestEffort = args.bestEffort
            case .say(let args):
                transport = args.transport
                bestEffort = args.bestEffort
            case .help, .hook:
                return HookExecutionResult(exitCode: 0, stdout: nil, stderr: nil)
            }

            let context = HookDispatchContext(transport: transport, environment: environment)
            let outcome = dispatcher.dispatch(command: command, context: context)
            switch outcome {
            case .delivered, .failedFailOpen:
                return HookExecutionResult(exitCode: 0, stdout: nil, stderr: nil)
            case .skippedNotConfigured:
                if bestEffort {
                    return HookExecutionResult(exitCode: 0, stdout: nil, stderr: nil)
                }
                return HookExecutionResult(
                    exitCode: 1,
                    stdout: nil,
                    stderr: "ERROR: helper transport is not enabled in this build\n"
                )
            case .failedStrict(let code, let message):
                if bestEffort {
                    return HookExecutionResult(exitCode: 0, stdout: nil, stderr: nil)
                }
                let safeCode = code == 0 ? 1 : code
                let safeMsg = HookTextSanitizer.sanitizeErrorMessage(message)
                return HookExecutionResult(exitCode: safeCode, stdout: nil, stderr: "ERROR: \(safeMsg)\n")
            }
        }
    }

    private static func runSay(
        arguments: [String],
        environment: [String: String],
        dispatcher: HookEventDispatching
    ) -> HookExecutionResult {
        switch AgentSayParser.parse(arguments: arguments, environment: environment) {
        case .failure(let error):
            return HookExecutionResult(exitCode: error.exitCode, stdout: nil, stderr: "ERROR: \(error.message)\n")
        case .success(.help):
            return HookExecutionResult(exitCode: 0, stdout: AgentSayParser.usageText, stderr: nil)
        case .success(.say(let args)):
            let context = HookDispatchContext(transport: args.transport, environment: environment)
            let outcome = dispatcher.dispatch(command: .say(args), context: context)
            switch outcome {
            case .delivered, .failedFailOpen:
                return HookExecutionResult(exitCode: 0, stdout: nil, stderr: nil)
            case .skippedNotConfigured:
                if args.bestEffort {
                    return HookExecutionResult(exitCode: 0, stdout: nil, stderr: nil)
                }
                return HookExecutionResult(
                    exitCode: 1,
                    stdout: nil,
                    stderr: "ERROR: helper transport is not enabled in this build\n"
                )
            case .failedStrict(let code, let message):
                if args.bestEffort {
                    return HookExecutionResult(exitCode: 0, stdout: nil, stderr: nil)
                }
                let safeCode = code == 0 ? 1 : code
                let safeMsg = HookTextSanitizer.sanitizeErrorMessage(message)
                return HookExecutionResult(exitCode: safeCode, stdout: nil, stderr: "ERROR: \(safeMsg)\n")
            }
        }
    }
}
