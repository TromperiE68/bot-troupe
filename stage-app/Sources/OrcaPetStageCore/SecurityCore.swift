import CoreFoundation
import Darwin
import Foundation
import Security

// MARK: - Strict JSON Value Extraction (Fixes Foundation Bool-as-NSNumber Ambiguity)

public enum JSONTypeHelper {
    public static func isCFBoolean(_ value: Any) -> Bool {
        guard let num = value as? NSNumber else { return false }
        return CFGetTypeID(num) == CFBooleanGetTypeID()
    }

    public static func bool(_ value: Any?) -> Bool? {
        guard let value, isCFBoolean(value), let b = value as? Bool else {
            return nil
        }
        return b
    }

    public static func double(_ value: Any?) -> Double? {
        guard let value, !isCFBoolean(value), let num = value as? NSNumber else {
            return nil
        }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    public static func int(_ value: Any?) -> Int? {
        guard let value, !isCFBoolean(value), let num = value as? NSNumber else {
            return nil
        }
        let d = num.doubleValue
        guard d.isFinite, d >= Double(Int.min), d <= Double(Int.max) else { return nil }
        return num.intValue
    }
}

// MARK: - Private File & Directory Permissions (0700 / 0600)

public enum FilePermissions {
    public static func ensurePrivateDirectory(_ dir: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: dir.path)
    }

    @discardableResult
    public static func writePrivateFile(_ data: Data, to fileURL: URL) -> Bool {
        let dirURL = fileURL.deletingLastPathComponent()
        ensurePrivateDirectory(dirURL)
        let dirFD = Darwin.open(dirURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return false }
        defer { Darwin.close(dirFD) }

        var dirStat = stat()
        guard Darwin.fstat(dirFD, &dirStat) == 0,
              dirStat.st_uid == Darwin.getuid(),
              (dirStat.st_mode & 0o022) == 0 else {
            return false
        }

        let targetName = fileURL.lastPathComponent
        guard !targetName.isEmpty, targetName != ".", targetName != "..", !targetName.contains("/") else {
            return false
        }

        var existingStat = stat()
        if Darwin.fstatat(dirFD, targetName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFREG,
                  existingStat.st_nlink == 1,
                  existingStat.st_uid == Darwin.getuid() else {
                return false
            }
        }

        let tempName = ".\(targetName).tmp.\(Darwin.getpid()).\(AuthTokenManager.generateHexToken(byteCount: 8))"
        let fd = Darwin.openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }

        var succeeded = false
        defer {
            Darwin.close(fd)
            if !succeeded {
                _ = Darwin.unlinkat(dirFD, tempName, 0)
            }
        }

        guard Darwin.fchmod(fd, 0o600) == 0 else { return false }
        let wroteAll: Bool = data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        guard wroteAll, Darwin.fsync(fd) == 0 else { return false }
        guard Darwin.renameat(dirFD, tempName, dirFD, targetName) == 0 else { return false }
        _ = Darwin.fsync(dirFD)
        succeeded = true
        return true
    }

    public static func hardenExistingFile(_ fileURL: URL) {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              st.st_uid == Darwin.getuid() else {
            return
        }
        _ = Darwin.fchmod(fd, 0o600)
    }
}

// MARK: - Path Redaction

public enum PathRedactor {
    public static func redact(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if trimmed == home {
            return "~"
        }
        if trimmed.hasPrefix(home + "/") {
            return "~/" + String(trimmed.dropFirst(home.count + 1))
        }

        // Also redact any other /Users/<name>/... or /home/<name>/... prefix
        if trimmed.hasPrefix("/Users/") {
            let rest = trimmed.dropFirst("/Users/".count)
            if let slash = rest.firstIndex(of: "/") {
                return "~/" + String(rest[rest.index(after: slash)...])
            }
            return "~"
        }
        if trimmed.hasPrefix("/home/") {
            let rest = trimmed.dropFirst("/home/".count)
            if let slash = rest.firstIndex(of: "/") {
                return "~/" + String(rest[rest.index(after: slash)...])
            }
            return "~"
        }
        return trimmed
    }
}

// MARK: - Loopback URL Validation (Anti-SSRF)

public enum LoopbackURLValidator {
    public static func isLoopbackHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]" {
            return true
        }
        // Reject decimal/octal/hex/IPv4-mapped tricks; allow strict 127.x.x.x only if valid dotted-quad?
        // Strict default: only explicit 127.0.0.1, localhost, ::1.
        return false
    }

    public static func validateTTSURL(_ raw: String?, allowNonLoopback: Bool) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        if !allowNonLoopback && !isLoopbackHost(host) {
            return nil
        }
        return url
    }
}

// MARK: - Local Auth Token Manager

public final class AuthTokenManager: @unchecked Sendable {
    public let fileURL: URL

    public static var defaultFileURL: URL {
        let env = ProcessInfo.processInfo.environment
        if let path = env["ORCA_PET_STAGE_TOKEN_PATH"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/orca-pet-stage/auth.token")
    }

    public init(fileURL: URL = AuthTokenManager.defaultFileURL) {
        self.fileURL = fileURL
    }

    public func loadOrCreateToken() -> String {
        if let existing = loadValidToken() {
            FilePermissions.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
            FilePermissions.hardenExistingFile(fileURL)
            return existing
        }
        let generated = Self.generateHexToken(byteCount: 32)
        _ = FilePermissions.writePrivateFile(Data((generated + "\n").utf8), to: fileURL)
        return generated
    }

    public func loadValidToken() -> String? {
        guard case .ok(let token) = inspectTokenFile(requireStrictMode0600: false) else {
            return nil
        }
        return token
    }

    public func tokenHealth() -> TokenHealth {
        switch inspectTokenFile(requireStrictMode0600: true) {
        case .ok:
            return .ok
        case .missing:
            return .missing
        case .unreadable:
            return .unreadable
        case .invalidFormat:
            return .invalidFormat
        }
    }

    private enum TokenInspection {
        case ok(String)
        case missing
        case unreadable
        case invalidFormat
    }

    private func inspectTokenFile(requireStrictMode0600: Bool) -> TokenInspection {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .missing : .unreadable
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              st.st_uid == Darwin.getuid() else {
            return .unreadable
        }

        let forbiddenBits: mode_t = requireStrictMode0600 ? 0o077 : 0o022
        guard (st.st_mode & forbiddenBits) == 0 else {
            return .unreadable
        }

        guard st.st_size > 0, st.st_size <= 512 else {
            return .invalidFormat
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 513)
        while data.count <= 512 {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                return .unreadable
            }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if data.count > 512 {
                return .invalidFormat
            }
        }

        guard let raw = String(data: data, encoding: .utf8) else {
            return .invalidFormat
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 32, trimmed.count <= 256 else { return .invalidFormat }
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF-_")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return .invalidFormat }
        return .ok(trimmed)
    }

    public static func generateHexToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}

// MARK: - Strict HTTP Request Parser & Security Guard

public struct ParsedHTTPRequest: Equatable, Sendable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data

    public init(method: String, path: String, headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

public enum HTTPParseResult: Equatable, Sendable {
    case incomplete
    case parsed(ParsedHTTPRequest)
    case error(statusCode: Int, statusText: String, code: String)
}

public enum HTTPRequestParser {
    public static let maxBodyBytes: Int = 256 * 1024
    public static let maxHeaderBytes: Int = 16 * 1024

    public static func parse(_ data: Data) -> HTTPParseResult {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: delimiter) else {
            if data.count > maxHeaderBytes {
                return .error(statusCode: 431, statusText: "Request Header Fields Too Large", code: "headers_too_large")
            }
            return .incomplete
        }

        if range.lowerBound > maxHeaderBytes {
            return .error(statusCode: 431, statusText: "Request Header Fields Too Large", code: "headers_too_large")
        }

        let headerData = data[..<range.lowerBound]
        guard let headerStr = String(data: headerData, encoding: .utf8) else {
            return .error(statusCode: 400, statusText: "Bad Request", code: "invalid_headers")
        }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .error(statusCode: 400, statusText: "Bad Request", code: "invalid_request_line")
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard (parts.count == 2 || parts.count == 3), !parts[0].isEmpty, !parts[1].isEmpty else {
            return .error(statusCode: 400, statusText: "Bad Request", code: "invalid_request_line")
        }
        if parts.count == 3 && parts[2] != "HTTP/1.1" && parts[2] != "HTTP/1.0" {
            return .error(statusCode: 400, statusText: "Bad Request", code: "invalid_request_line")
        }

        let rawMethod = String(parts[0])
        guard rawMethod.unicodeScalars.allSatisfy({ ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) }) else {
            return .error(statusCode: 400, statusText: "Bad Request", code: "invalid_request_line")
        }
        let method = rawMethod.uppercased()
        let rawTarget = String(parts[1])
        guard rawTarget.hasPrefix("/"),
              !rawTarget.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return .error(statusCode: 400, statusText: "Bad Request", code: "invalid_request_line")
        }
        let withoutFragment = rawTarget.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawTarget
        let path = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutFragment

        var headers: [String: String] = [:]
        var parsedContentLength: Int? = nil

        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .error(statusCode: 400, statusText: "Bad Request", code: "malformed_header")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty,
                  !key.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }),
                  !val.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                return .error(statusCode: 400, statusText: "Bad Request", code: "malformed_header")
            }

            if key == "transfer-encoding" {
                return .error(statusCode: 501, statusText: "Not Implemented", code: "chunked_not_supported")
            }

            if key == "content-length" {
                guard !val.isEmpty, val.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else {
                    return .error(statusCode: 400, statusText: "Bad Request", code: "invalid_content_length")
                }
                guard let len = Int(val), len >= 0 else {
                    return .error(statusCode: 400, statusText: "Bad Request", code: "invalid_content_length")
                }
                if let prev = parsedContentLength, prev != len {
                    return .error(statusCode: 400, statusText: "Bad Request", code: "conflicting_content_length")
                }
                parsedContentLength = len
            }

            if let existing = headers[key] {
                headers[key] = existing + ", " + val
            } else {
                headers[key] = val
            }
        }

        let contentLength = parsedContentLength ?? 0
        if contentLength > maxBodyBytes {
            return .error(statusCode: 413, statusText: "Payload Too Large", code: "payload_too_large")
        }

        let bodyStart = range.upperBound
        let availableBodyCount = data.count - bodyStart
        if availableBodyCount < contentLength {
            return .incomplete
        }

        let endIdx = bodyStart + contentLength
        let body = contentLength > 0 ? Data(data[bodyStart..<endIdx]) : Data()
        return .parsed(ParsedHTTPRequest(method: method, path: path, headers: headers, body: body))
    }
}

public struct HTTPErrorDetail: Error, Equatable, Sendable {
    public let statusCode: Int
    public let statusText: String
    public let code: String

    public init(statusCode: Int, statusText: String, code: String) {
        self.statusCode = statusCode
        self.statusText = statusText
        self.code = code
    }
}

public enum HTTPSecurityGuard {
    public static func validate(
        request: ParsedHTTPRequest,
        port: UInt16,
        expectedToken: String
    ) -> HTTPErrorDetail? {
        // 1. Strict Host header validation (anti-DNS-rebinding)
        guard let rawHost = request.header("host")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawHost.isEmpty else {
            return HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "invalid_host")
        }
        let allowedHosts: Set<String> = [
            "127.0.0.1:\(port)",
            "localhost:\(port)",
            "[::1]:\(port)"
        ]
        guard allowedHosts.contains(rawHost) else {
            return HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "invalid_host")
        }

        // 2. Reject browser cross-site fetches
        if let fetchSite = request.header("sec-fetch-site")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           fetchSite == "cross-site" {
            return HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "cross_site_forbidden")
        }

        // 3. Validate Origin if present (only loopback / orca:// / app:// allowed)
        if let rawOrigin = request.header("origin")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOrigin.isEmpty {
            guard isAllowedOrigin(rawOrigin) else {
                return HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "invalid_origin")
            }
        }

        // 4. Strong Bearer / X-Orca-Pet-Token auth on EVERY endpoint except minimal public GET /health
        let isPublicHealth = (request.method == "GET" && request.path == "/health")
        if !isPublicHealth {
            guard let supplied = extractToken(from: request),
                  !expectedToken.isEmpty,
                  AuthTokenManager.constantTimeEqual(supplied, expectedToken) else {
                return HTTPErrorDetail(statusCode: 401, statusText: "Unauthorized", code: "unauthorized")
            }
        }

        // 5. Write endpoints require application/json (except empty-body POST /ui/open-settings per docs/orca.md)
        if request.method == "POST" || request.method == "PUT" || request.method == "PATCH" || request.method == "DELETE" {
            let allowsEmptyWithoutContentType = (
                request.method == "POST"
                    && request.path == "/ui/open-settings"
                    && request.body.isEmpty
            )
            if let rawContentType = request.header("content-type") {
                let mediaType = rawContentType
                    .split(separator: ";", maxSplits: 1)
                    .first?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() ?? ""
                guard mediaType == "application/json" else {
                    return HTTPErrorDetail(statusCode: 415, statusText: "Unsupported Media Type", code: "unsupported_media_type")
                }
            } else if !allowsEmptyWithoutContentType {
                return HTTPErrorDetail(statusCode: 415, statusText: "Unsupported Media Type", code: "unsupported_media_type")
            }
        }

        return nil
    }

    public static func isAllowedOrigin(_ rawOrigin: String) -> Bool {
        let lower = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "null" { return false }
        guard let url = URL(string: lower),
              let scheme = url.scheme,
              let host = url.host,
              !host.isEmpty,
              url.user == nil,
              url.password == nil else {
            return false
        }
        if scheme == "orca" || scheme == "app" {
            return true
        }
        guard scheme == "http" || scheme == "https" else {
            return false
        }
        return LoopbackURLValidator.isLoopbackHost(host)
    }

    public static func extractToken(from request: ParsedHTTPRequest) -> String? {
        let headerTokenRaw = request.header("x-orca-pet-token")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let headerToken = (headerTokenRaw?.isEmpty == false) ? headerTokenRaw : nil

        var bearerToken: String? = nil
        if let auth = request.header("authorization")?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let prefix = "bearer "
            if auth.lowercased().hasPrefix(prefix) {
                let candidate = String(auth.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                bearerToken = candidate.isEmpty ? nil : candidate
            }
        }

        if let h = headerToken, let b = bearerToken {
            return AuthTokenManager.constantTimeEqual(h, b) ? h : nil
        }
        return headerToken ?? bearerToken
    }
}

// MARK: - v0.5.0 Route Policy, Strict Body Validators & Redacted Projections

public enum StageRouteAction: Equatable, Sendable {
    case health
    case state
    case interactions
    case event
    case sync
    case interaction
    case bubble
    case openSettings
    case orcaPresentation
    case adaptersCapabilities
    case adaptersRegister
    case adaptersRenew
    case adaptersRelease
    case forbiddenConfig
    case notFound
}

public enum StageRouteValidator {
    public static let maxJSONDepth: Int = 32

    private static let forbiddenConfigKeysLower: Set<String> = [
        "schemaversion", "schema_version",
        "displaymode", "display_mode",
        "bubblestyle", "bubble_style",
        "maxconcurrentpets", "max_concurrent_pets",
        "maxvisiblepets", "max_visible_pets",
        "keepvisiblewhileworking", "keep_visible_while_working",
        "lingerseconds", "linger_seconds",
        "botkeepvisiblewhileworking", "bot_keep_visible_while_working",
        "botlingerseconds", "bot_linger_seconds",
        "hostmode", "host_mode",
        "enabled", "paused", "pauseuntil", "pause_until",
        "pinnedbots", "pinned_bots",
        "dutybot", "duty_bot",
        "botpets", "bot_pets",
        "botcolors", "bot_colors",
        "petsdirs", "pets_dirs",
        "customhostapps", "custom_host_apps",
        "ttsstatusurl", "tts_status_url",
        "ttsspeakurl", "tts_speak_url",
        "ttsspeakcommand", "tts_speak_command",
        "allownonloopbacktts", "allow_non_loopback_tts",
        "ttscommandconfirmedhash", "tts_command_confirmed_hash",
        "ttscommandpendingconfirmation", "tts_command_pending_confirmation",
        "voicemode", "voice_mode",
        "askingsoundenabled", "asking_sound_enabled",
        "donesoundenabled", "done_sound_enabled",
        "crosspetbridgeenabled", "crosspet_bridge_enabled",
        "crosspetstatedir", "crosspet_state_dir",
        "dockedge", "dock_edge",
        "appearancescope", "appearance_scope",
        "languageoverride", "language_override",
        "hideinfullscreen", "hide_in_fullscreen",
        "optionpassthroughenabled", "option_passthrough_enabled",
        "edgepeekenabled", "edge_peek_enabled",
        "interactioneffectsenabled", "interaction_effects_enabled",
        "showdiscoveredbots", "show_discovered_bots",
        "verified", "trusted", "authenticated", "hook_written_at_ms", "hookwrittenatms"
    ]

    public static func classify(method: String, path: String) -> StageRouteAction {
        let upper = method.uppercased()
        if path == "/config" {
            return .forbiddenConfig
        }
        switch (upper, path) {
        case ("GET", "/health"):
            return .health
        case ("GET", "/state"):
            return .state
        case ("GET", "/interactions"):
            return .interactions
        case ("POST", "/event"):
            return .event
        case ("POST", "/sync"):
            return .sync
        case ("POST", "/interaction"), ("POST", "/handoff"):
            return .interaction
        case ("POST", "/bubble"):
            return .bubble
        case ("POST", "/ui/open-settings"):
            return .openSettings
        case ("POST", "/orca/presentation"):
            return .orcaPresentation
        case ("GET", "/adapters/capabilities"):
            return .adaptersCapabilities
        case ("POST", "/adapters/register"):
            return .adaptersRegister
        case ("POST", "/adapters/renew"):
            return .adaptersRenew
        case ("POST", "/adapters/release"):
            return .adaptersRelease
        default:
            return .notFound
        }
    }

    public static func validateOpenSettingsBody(_ body: Data) -> Result<Void, HTTPErrorDetail> {
        guard body.count <= HTTPRequestParser.maxBodyBytes else {
            return .failure(HTTPErrorDetail(statusCode: 413, statusText: "Payload Too Large", code: "payload_too_large"))
        }
        guard !body.isEmpty else {
            return .success(())
        }
        guard let text = String(data: body, encoding: .utf8) else {
            return .failure(HTTPErrorDetail(statusCode: 400, statusText: "Bad Request", code: "invalid_open_settings_body"))
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .success(())
        }
        guard !HookJSONInspector.exceedsMaxDepth(body, maxDepth: 4),
              findDuplicateJSONKey(in: body, maxDepth: 4) == nil,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              obj.isEmpty else {
            return .failure(HTTPErrorDetail(statusCode: 400, statusText: "Bad Request", code: "invalid_open_settings_body"))
        }
        return .success(())
    }

    public static func validateOrcaPresentationBody(_ body: Data) -> Result<Bool, HTTPErrorDetail> {
        guard body.count <= HTTPRequestParser.maxBodyBytes else {
            return .failure(HTTPErrorDetail(statusCode: 413, statusText: "Payload Too Large", code: "payload_too_large"))
        }
        guard !body.isEmpty,
              !HookJSONInspector.exceedsMaxDepth(body, maxDepth: maxJSONDepth),
              findDuplicateJSONKey(in: body, maxDepth: maxJSONDepth) == nil,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .failure(HTTPErrorDetail(statusCode: 400, statusText: "Bad Request", code: "invalid_json"))
        }
        if let forbidden = containsForbiddenConfigKey(in: obj) {
            return .failure(HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "forbidden_field_\(forbidden)"))
        }
        guard obj.count == 1, let rawValue = obj["orca_split_named_bots"] else {
            let code = obj.keys.contains("orca_split_named_bots") ? "unexpected_fields" : "missing_orca_split_named_bots"
            return .failure(HTTPErrorDetail(statusCode: 400, statusText: "Bad Request", code: code))
        }
        guard let split = JSONTypeHelper.bool(rawValue) else {
            return .failure(HTTPErrorDetail(statusCode: 400, statusText: "Bad Request", code: "invalid_orca_split_named_bots"))
        }
        return .success(split)
    }

    public static func validateSyncBody(_ body: Data) -> Result<[String: Any], HTTPErrorDetail> {
        guard body.count <= HTTPRequestParser.maxBodyBytes else {
            return .failure(HTTPErrorDetail(statusCode: 413, statusText: "Payload Too Large", code: "payload_too_large"))
        }
        guard !body.isEmpty,
              !HookJSONInspector.exceedsMaxDepth(body, maxDepth: maxJSONDepth),
              findDuplicateJSONKey(in: body, maxDepth: maxJSONDepth) == nil,
              var obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .failure(HTTPErrorDetail(statusCode: 400, statusText: "Bad Request", code: "invalid_json"))
        }
        if let forbidden = containsForbiddenConfigKey(in: obj) {
            return .failure(HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "forbidden_field_\(forbidden)"))
        }
        if let rawV = obj["v"], !(rawV is NSNull) {
            guard let version = JSONTypeHelper.int(rawV), version == 1 else {
                return .failure(HTTPErrorDetail(statusCode: 400, statusText: "Bad Request", code: "unsupported_sync_version"))
            }
        }
        if let rawType = obj["type"] {
            guard let typeStr = rawType as? String,
                  typeStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "sync" else {
                return .failure(HTTPErrorDetail(statusCode: 400, statusText: "Bad Request", code: "invalid_sync_type"))
            }
        }
        let rawSource = obj["source"] ?? obj["origin"]
        if let rawSource, !(rawSource is NSNull) {
            guard let sourceStr = rawSource as? String else {
                return .failure(HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "forbidden_sync_source"))
            }
            let normalized = sourceStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized == "orca" || normalized == "orca-plugin" || normalized == "orca_plugin" else {
                return .failure(HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "forbidden_sync_source"))
            }
        } else {
            return .failure(HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "forbidden_sync_source"))
        }
        obj["type"] = "sync"
        return .success(obj)
    }

    public static func validateJSONObjectBody(_ body: Data, maxDepth: Int = StageRouteValidator.maxJSONDepth) -> Result<[String: Any], HTTPErrorDetail> {
        guard body.count <= HTTPRequestParser.maxBodyBytes else {
            return .failure(HTTPErrorDetail(statusCode: 413, statusText: "Payload Too Large", code: "payload_too_large"))
        }
        guard !body.isEmpty,
              !HookJSONInspector.exceedsMaxDepth(body, maxDepth: maxDepth),
              findDuplicateJSONKey(in: body, maxDepth: maxDepth) == nil,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .failure(HTTPErrorDetail(statusCode: 400, statusText: "Bad Request", code: "invalid_json"))
        }
        if let forbidden = containsForbiddenConfigKey(in: obj) {
            return .failure(HTTPErrorDetail(statusCode: 403, statusText: "Forbidden", code: "forbidden_field_\(forbidden)"))
        }
        return .success(obj)
    }

    public static func containsForbiddenConfigKey(in object: [String: Any], maxDepth: Int = StageRouteValidator.maxJSONDepth) -> String? {
        func scan(_ value: Any, depth: Int) -> String? {
            guard depth <= maxDepth else { return nil }
            if let dict = value as? [String: Any] {
                for (k, v) in dict {
                    let lower = k.lowercased()
                    if forbiddenConfigKeysLower.contains(lower) {
                        return lower
                    }
                    if let nested = scan(v, depth: depth + 1) {
                        return nested
                    }
                }
            } else if let arr = value as? [Any] {
                for item in arr {
                    if let nested = scan(item, depth: depth + 1) {
                        return nested
                    }
                }
            }
            return nil
        }
        return scan(object, depth: 0)
    }

    /// Minimal public `GET /health` payload: never leaks paths, tokens, PID, port, sessions, or config.
    public static func buildHealthPayload(version: String) -> [String: Any] {
        [
            "ok": true,
            "status": "ok",
            "schema_version": StageProtocol.snapshotSchemaVersion,
            "version": version
        ]
    }

    /// Slim redacted v2 `GET /state` summary for diagnostics and the Orca status card (`docs/orca.md`).
    /// Never exposes tokens, raw payloads, session IDs, full paths, internal bot names, or prompts.
    public static func buildStatePayload(
        snapshot: Snapshot,
        orcaConnection: HarnessConnectionSnapshot? = nil
    ) -> [String: Any] {
        let resolvedOrcaConn = orcaConnection
            ?? snapshot.harnesses.first(where: { $0.harness.isOrca })?.connection

        var orcaConnDict: [String: Any] = [
            "state": (resolvedOrcaConn?.state ?? .notConnected).rawValue,
            "handshake_verified": resolvedOrcaConn?.isHandshakeVerified ?? false
        ]
        if let resolvedOrcaConn,
           (resolvedOrcaConn.state == .pendingHandshake || resolvedOrcaConn.state == .connected),
           let connId = resolvedOrcaConn.connectionId,
           !connId.isEmpty {
            orcaConnDict["connection_id"] = connId
        }

        let slimHarnesses: [[String: Any]] = snapshot.harnesses.map { item in
            [
                "harness": item.harness.rawValue,
                "detected": item.detected,
                "connection": [
                    "state": item.connection.state.rawValue,
                    "handshake_verified": item.connection.isHandshakeVerified
                ],
                "urgency": item.urgency.rawValue,
                "active_session_count": item.activeSessionCount,
                "badge_count": item.badgeCount,
                "pinned_always_visible": item.pinnedAlwaysVisible,
                "hidden": item.hidden
            ]
        }

        var payload: [String: Any] = [
            "schema_version": StageProtocol.snapshotSchemaVersion,
            "ok": true,
            "runtime_state": snapshot.runtimeState.rawValue,
            "language": snapshot.language.rawValue,
            "visible": snapshot.visible,
            "visibility_reason": snapshot.visibilityReason,
            "connected_harness_count": snapshot.connectedHarnessCount,
            "total_active_sessions": snapshot.totalActiveSessions,
            "total_badge_count": snapshot.totalBadgeCount,
            "has_any_asking": snapshot.hasAnyAsking,
            "orca_split_named_bots": snapshot.orcaSplitNamedBots,
            "first_run_onboarding_needed": snapshot.firstRunOnboardingNeeded,
            "orca_connection": orcaConnDict,
            "harnesses": slimHarnesses,
            "diagnostics": [
                "token_health": snapshot.diagnostics.tokenHealth.rawValue,
                "uptime_sec": (snapshot.diagnostics.uptimeSec * 10.0).rounded() / 10.0,
                "pet_assets_count": snapshot.diagnostics.petAssetsCount,
                "using_procedural_fallback": snapshot.diagnostics.usingProceduralFallback
            ]
        ]
        if let pausedUntilMs = snapshot.pausedUntilMs {
            payload["paused_until_ms"] = pausedUntilMs
        }
        return payload
    }

    public static func findDuplicateJSONKey(in data: Data, maxDepth: Int = StageRouteValidator.maxJSONDepth) -> String? {
        enum ContainerKind {
            case object(seen: Set<String>, expectingKey: Bool)
            case array
        }
        var stack: [ContainerKind] = []
        let bytes = Array(data)
        var i = 0
        let count = bytes.count

        func skipWhitespace() {
            while i < count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    i += 1
                } else {
                    break
                }
            }
        }

        func parseJSONString() -> String? {
            guard i < count, bytes[i] == 0x22 else { return nil }
            let start = i
            i += 1
            while i < count {
                let b = bytes[i]
                if b == 0x5C {
                    i += 2
                } else if b == 0x22 {
                    i += 1
                    let slice = Data(bytes[start..<i])
                    return try? JSONDecoder().decode(String.self, from: slice)
                } else {
                    i += 1
                }
            }
            return nil
        }

        while i < count {
            skipWhitespace()
            guard i < count else { break }
            let b = bytes[i]
            switch b {
            case 0x7B: // '{'
                if stack.count >= maxDepth { return nil }
                if case .object(let seen, false)? = stack.last {
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: true)
                }
                stack.append(.object(seen: [], expectingKey: true))
                i += 1
            case 0x7D: // '}'
                if !stack.isEmpty { stack.removeLast() }
                i += 1
            case 0x5B: // '['
                if stack.count >= maxDepth { return nil }
                if case .object(let seen, false)? = stack.last {
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: true)
                }
                stack.append(.array)
                i += 1
            case 0x5D: // ']'
                if !stack.isEmpty { stack.removeLast() }
                i += 1
            case 0x3A: // ':'
                if case .object(let seen, true)? = stack.last {
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: false)
                }
                i += 1
            case 0x2C: // ','
                if case .object(let seen, _)? = stack.last {
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: true)
                }
                i += 1
            case 0x22: // '"'
                if case .object(var seen, true)? = stack.last {
                    guard let key = parseJSONString() else { return nil }
                    if !seen.insert(key).inserted {
                        return key
                    }
                    stack[stack.count - 1] = .object(seen: seen, expectingKey: true)
                } else {
                    _ = parseJSONString()
                }
            default:
                i += 1
            }
        }
        return nil
    }
}

// MARK: - Reversible Entity Key Bridge (Never calls PetTarget.fromLegacyBotId on "orca:<slug>")

public enum EntityKeyBridge {
    public static func petTarget(from raw: String) -> PetTarget? {
        guard let key = PersistedEntityKey(raw: raw) else { return nil }
        switch key {
        case .orcaBot(let slug):
            return .orcaBot(botId: slug)
        case .flat(let id):
            if let harness = HarnessIdNormalizer.normalize(id) {
                return .harness(harness)
            }
            return .orcaBot(botId: id)
        }
    }

    public static func pinnedHarnesses(from pinnedBots: [String]) -> Set<HarnessID> {
        var result = Set<HarnessID>()
        for raw in pinnedBots {
            guard let key = PersistedEntityKey(raw: raw) else { continue }
            if case .flat(let id) = key, let harness = HarnessIdNormalizer.normalize(id) {
                result.insert(harness)
            }
        }
        return result
    }

    /// Always returns a non-nil set containing only canonical `"orca:<slug>"` keys and unambiguous legacy non-harness flat slugs.
    /// First-class harness IDs/aliases (e.g. `"codex"`, `"orca"`) are never included.
    public static func pinnedOrcaBots(from pinnedBots: [String]) -> Set<String> {
        var result = Set<String>()
        for raw in pinnedBots {
            guard let key = PersistedEntityKey(raw: raw) else { continue }
            switch key {
            case .orcaBot:
                result.insert(key.storageKey)
            case .flat(let id):
                if !HarnessIdNormalizer.isHarnessOrAlias(id) {
                    result.insert(id)
                }
            }
        }
        return result
    }

    /// Keeps `.harness(.orca)` and `.orcaBot(botId:)` strictly separate so `countHiddenPets` never double-counts.
    public static func hiddenTargets(from hiddenBots: [String]) -> Set<PetTarget> {
        var result = Set<PetTarget>()
        for raw in hiddenBots {
            if let target = petTarget(from: raw) {
                result.insert(target)
            }
        }
        return result
    }

    public static func anchoredTargets<S: Sequence>(fromKeys keys: S) -> Set<PetTarget> where S.Element == String {
        var result = Set<PetTarget>()
        for raw in keys {
            if let target = petTarget(from: raw) {
                result.insert(target)
            }
        }
        return result
    }

    public static func peekEdges(from persisted: [String: PeekEdge]) -> [PetTarget: PeekEdge] {
        var result: [PetTarget: PeekEdge] = [:]
        for (raw, edge) in persisted {
            if let target = petTarget(from: raw) {
                result[target] = edge
            }
        }
        return result
    }

    public static func sanitizePersistedState(_ state: PersistedStageState) -> PersistedStageState {
        let guideId = BotRegistry.onboardingGuideProfileId
        return PersistedStageState(
            schemaVersion: state.schemaVersion,
            placements: state.placements.filter { $0.key != guideId },
            hiddenBots: state.hiddenBots.filter { $0 != guideId },
            peekEdges: state.peekEdges.filter { $0.key != guideId },
            unknownFields: state.unknownFields
        )
    }
}

// MARK: - Shared Pure HTTP Route Dispatcher (Reused verbatim by StageController & RouteTests)

public struct StageRouteResponse: Equatable, Sendable {
    public let statusCode: Int
    public let statusText: String
    public let body: Data

    public init(statusCode: Int, statusText: String, body: Data) {
        self.statusCode = statusCode
        self.statusText = statusText
        self.body = body
    }

    public static func json(_ object: Any, statusCode: Int = 200, statusText: String = "OK") -> StageRouteResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return StageRouteResponse(statusCode: statusCode, statusText: statusText, body: data)
    }

    public static func error(
        _ code: String,
        statusCode: Int = 400,
        statusText: String = "Bad Request",
        extra: [String: Any] = [:]
    ) -> StageRouteResponse {
        var payload: [String: Any] = ["ok": false, "error": code]
        for (k, v) in extra {
            payload[k] = v
        }
        return json(payload, statusCode: statusCode, statusText: statusText)
    }
}

public final class StageRouteDispatcher {
    public let port: UInt16
    public let authToken: String
    public let version: String
    public let sessionStore: SessionStore
    public let snapshotContextProvider: () -> SnapshotContext
    public let onVerifiedHandshake: (HarnessID, String, Int64) -> Void
    public let onOpenSettings: () -> Bool
    public let onSetOrcaPresentation: (Bool) -> Result<Bool, HTTPErrorDetail>
    public let onSnapshotUpdated: (Snapshot, Double) -> Void
    public let nowProvider: () -> Double
    public let allowInteractionsProvider: () -> Bool
    public let interactionAuditBuffer: InteractionAuditBuffer
    public let adapterRegistry: AdapterRegistry
    private let interactionDedupeLock = NSLock()
    private var seenHTTPInteractionIds = Set<String>()
    private var seenHTTPInteractionOrder: [String] = []
    private static let maxSeenHTTPInteractionIds = 512

    public init(
        port: UInt16,
        authToken: String,
        version: String = "1.1.0",
        sessionStore: SessionStore,
        snapshotContextProvider: @escaping () -> SnapshotContext,
        onVerifiedHandshake: @escaping (HarnessID, String, Int64) -> Void,
        onOpenSettings: @escaping () -> Bool,
        onSetOrcaPresentation: @escaping (Bool) -> Result<Bool, HTTPErrorDetail>,
        onSnapshotUpdated: @escaping (Snapshot, Double) -> Void,
        nowProvider: @escaping () -> Double = { Date().timeIntervalSince1970 },
        allowInteractionsProvider: @escaping () -> Bool = { true },
        interactionAuditBuffer: InteractionAuditBuffer = InteractionAuditBuffer(),
        adapterRegistry: AdapterRegistry = AdapterRegistry()
    ) {
        self.port = port
        self.authToken = authToken
        self.version = version
        self.sessionStore = sessionStore
        self.snapshotContextProvider = snapshotContextProvider
        self.onVerifiedHandshake = onVerifiedHandshake
        self.onOpenSettings = onOpenSettings
        self.onSetOrcaPresentation = onSetOrcaPresentation
        self.onSnapshotUpdated = onSnapshotUpdated
        self.nowProvider = nowProvider
        self.allowInteractionsProvider = allowInteractionsProvider
        self.interactionAuditBuffer = interactionAuditBuffer
        self.adapterRegistry = adapterRegistry
        sessionStore.setPaseoSessionExpiryHandler { [weak sessionStore, weak adapterRegistry] expiredIds in
            guard let sessionStore, let adapterRegistry else { return }
            adapterRegistry.withSerializedLeaseOperation {
                let stillActive = sessionStore.activePaseoSessionIDs(in: Set(expiredIds))
                let reallyExpired = expiredIds.filter { !stillActive.contains($0) }
                if !reallyExpired.isEmpty {
                    adapterRegistry.releaseExpiredPaseoSessions(reallyExpired)
                }
            }
        }
    }

    public func handle(_ request: ParsedHTTPRequest, skipSecurityGuard: Bool = false) -> StageRouteResponse {
        if !skipSecurityGuard,
           let secErr = HTTPSecurityGuard.validate(request: request, port: port, expectedToken: authToken) {
            return .error(secErr.code, statusCode: secErr.statusCode, statusText: secErr.statusText)
        }

        let now = nowProvider()
        let nowMs = Int64((now * 1000.0).rounded())
        let provenance = EventProvenance(
            isAuthenticated: true,
            transport: .loopbackHTTP,
            receivedAtMs: nowMs
        )

        switch StageRouteValidator.classify(method: request.method, path: request.path) {
        case .health:
            return .json(StageRouteValidator.buildHealthPayload(version: version))

        case .state:
            let expiredIds = sweepExpiredAdapterLeases(now: now)
            let ctx = snapshotContextProvider()
            let snap = sessionStore.snapshot(context: ctx)
            if !expiredIds.isEmpty {
                onSnapshotUpdated(snap, now)
            }
            let orcaConn = sessionStore.connectionSnapshot(for: .orca)
            return .json(StageRouteValidator.buildStatePayload(snapshot: snap, orcaConnection: orcaConn))

        case .interactions:
            let records = interactionAuditBuffer.snapshot().map { $0.jsonObject() }
            return .json(["ok": true, "count": records.count, "interactions": records])

        case .forbiddenConfig:
            return .error("config_write_forbidden", statusCode: 403, statusText: "Forbidden")

        case .openSettings:
            if case .failure(let err) = StageRouteValidator.validateOpenSettingsBody(request.body) {
                return .error(err.code, statusCode: err.statusCode, statusText: err.statusText)
            }
            let opened = onOpenSettings()
            return opened
                ? .json(["ok": true])
                : .error("settings_unavailable", statusCode: 503, statusText: "Service Unavailable")

        case .orcaPresentation:
            switch StageRouteValidator.validateOrcaPresentationBody(request.body) {
            case .failure(let err):
                return .error(err.code, statusCode: err.statusCode, statusText: err.statusText)
            case .success(let split):
                switch onSetOrcaPresentation(split) {
                case .success(let appliedSplit):
                    return .json([
                        "ok": true,
                        "orca_split_named_bots": appliedSplit
                    ])
                case .failure(let err):
                    return .error(err.code, statusCode: err.statusCode, statusText: err.statusText)
                }
            }

        case .event:
            return handleEvent(body: request.body, provenance: provenance, now: now, nowMs: nowMs)

        case .sync:
            return handleSync(body: request.body, provenance: provenance, now: now, nowMs: nowMs)

        case .interaction:
            return handleInteraction(body: request.body, now: now)

        case .bubble:
            return handleBubble(body: request.body, now: now)

        case .adaptersCapabilities:
            return .json(adapterRegistry.capabilities().jsonObject())

        case .adaptersRegister:
            return handleAdaptersRegister(body: request.body, now: now, nowMs: nowMs)

        case .adaptersRenew:
            return handleAdaptersRenew(body: request.body, now: now, nowMs: nowMs)

        case .adaptersRelease:
            return handleAdaptersRelease(body: request.body, now: now, nowMs: nowMs)

        case .notFound:
            return .error("not_found", statusCode: 404, statusText: "Not Found")
        }
    }

    private func handleEvent(body: Data, provenance: EventProvenance, now: Double, nowMs: Int64) -> StageRouteResponse {
        let decodeResult = EventDecoder.decode(
            body,
            provenance: provenance,
            nowMs: nil,
            fallbackTimestampMs: nowMs
        )
        let ctx = snapshotContextProvider()
        switch decodeResult {
        case .failure(let error):
            let status: Int
            let text: String
            switch error {
            case .payloadTooLarge:
                status = 413
                text = "Payload Too Large"
            case .forbiddenConfigField:
                status = 403
                text = "Forbidden"
            default:
                status = 400
                text = "Bad Request"
            }
            return .error(error.description, statusCode: status, statusText: text)

        case .success(let payload):
            switch payload {
            case .agentStatus(let decoded):
                if decoded.event.source == .paseo {
                    var snapshotToNotify: Snapshot?
                    var needsSnapshotNotify = false
                    let response: StageRouteResponse = adapterRegistry.withSerializedLeaseOperation {
                        // Enforce Paseo adapter lease and session ownership atomically with ingest & recording.
                        let (leaseRes, expiredIds) = adapterRegistry.validateEventLease(
                            connectionId: decoded.event.connectionId,
                            source: .paseo,
                            sessionId: decoded.event.sessionId,
                            nowMs: nowMs
                        )
                        if !expiredIds.isEmpty {
                            _ = sessionStore.removeSessions(harness: .paseo, sessionIds: expiredIds, context: ctx, notify: false)
                        }
                        guard case .success(let lease) = leaseRes else {
                            if !expiredIds.isEmpty {
                                needsSnapshotNotify = true
                            }
                            if case .failure(let err) = leaseRes {
                                return .error(err.code, statusCode: err.httpStatus, statusText: err.httpStatusText)
                            }
                            return .error("lease_expired", statusCode: 409, statusText: "Conflict")
                        }

                        // Conservative unverified overlap policy: defer to standalone CLI when hook is installed or status unknown.
                        if case .deferToStandalone(let reason) = adapterRegistry.evaluatePaseoEventOverlap(
                            provider: decoded.event.adapterProvider
                        ) {
                            if !expiredIds.isEmpty {
                                needsSnapshotNotify = true
                            }
                            return .json([
                                "ok": true,
                                "accepted": false,
                                "reason": reason,
                                "handshake_verified": false
                            ])
                        }

                        // Yield late Paseo events when standalone CLI already latched the turn.
                        if adapterRegistry.shouldPaseoYieldToStandaloneLatch(
                            connectionId: lease.connectionId,
                            sessionId: decoded.event.sessionId,
                            turnId: decoded.event.turnId,
                            nowMs: nowMs
                        ) {
                            if !expiredIds.isEmpty {
                                needsSnapshotNotify = true
                            }
                            return .json([
                                "ok": true,
                                "accepted": false,
                                "reason": "standalone_turn_latched",
                                "handshake_verified": false
                            ])
                        }

                        let result = sessionStore.ingest(decoded, context: ctx)
                        if result.isAccepted, let sid = decoded.event.sessionId {
                            adapterRegistry.recordAdmittedSession(connectionId: lease.connectionId, sessionId: sid)
                        }
                        snapshotToNotify = result.snapshot
                        if case .rejected(let reason) = result.outcome {
                            return .json([
                                "ok": false,
                                "accepted": false,
                                "error": Self.rejectCode(for: reason),
                                "handshake_verified": false
                            ], statusCode: Self.rejectHTTPStatus(for: reason), statusText: Self.rejectHTTPStatusText(for: reason))
                        }
                        return .json([
                            "ok": true,
                            "accepted": true,
                            "handshake_verified": result.handshake == .verified || result.handshake == .refreshed,
                            "harness": decoded.event.harness.rawValue,
                            "state": decoded.event.state.rawValue
                        ])
                    }
                    if let snap = snapshotToNotify {
                        onSnapshotUpdated(snap, now)
                    } else if needsSnapshotNotify {
                        onSnapshotUpdated(sessionStore.snapshot(context: ctx), now)
                    }
                    // Drain any Paseo session expirations recorded during ingest strictly outside operationLock.
                    sessionStore.drainPendingPaseoExpiryNotifications()
                    return response
                } else if decoded.event.source == .hook, decoded.event.providerSessionDigest != nil {
                    // Certified claim arbitration BEFORE ingest/handshake.
                    var needsExpiredSnapshotNotify = false
                    let claimDecision: StandaloneClaimDecision = adapterRegistry.withSerializedLeaseOperation {
                        let (decision, expiredIds) = adapterRegistry.evaluateStandaloneClaimArbitration(
                            harness: decoded.event.harness,
                            providerSessionDigest: decoded.event.providerSessionDigest,
                            turnId: decoded.event.turnId,
                            nowMs: nowMs
                        )
                        if !expiredIds.isEmpty {
                            _ = sessionStore.removeSessions(harness: .paseo, sessionIds: expiredIds, context: ctx, notify: false)
                            if decision == .suppressForAdapterClaim {
                                needsExpiredSnapshotNotify = true
                            }
                        }
                        return decision
                    }
                    if claimDecision == .suppressForAdapterClaim {
                        if needsExpiredSnapshotNotify {
                            onSnapshotUpdated(sessionStore.snapshot(context: ctx), now)
                        }
                        return .json([
                            "ok": true,
                            "accepted": true,
                            "suppressed": "adapter_claim",
                            "handshake_verified": false
                        ])
                    }
                }

                let result = sessionStore.ingest(decoded, context: ctx)
                sessionStore.drainPendingPaseoExpiryNotifications()
                // Strictly only call HookInstaller.recordVerifiedHandshake when an authenticated real event returns `.verified`.
                if result.isAccepted,
                   result.handshake == .verified,
                   HarnessID.sevenTools.contains(decoded.event.harness),
                   let connId = decoded.event.connectionId,
                   !connId.isEmpty {
                    onVerifiedHandshake(decoded.event.harness, connId, decoded.event.occurredAtMs)
                }
                onSnapshotUpdated(result.snapshot, now)
                if case .rejected(let reason) = result.outcome {
                    return .json([
                        "ok": false,
                        "accepted": false,
                        "error": Self.rejectCode(for: reason),
                        "handshake_verified": false
                    ], statusCode: Self.rejectHTTPStatus(for: reason), statusText: Self.rejectHTTPStatusText(for: reason))
                }
                return .json([
                    "ok": true,
                    "accepted": true,
                    "handshake_verified": result.handshake == .verified || result.handshake == .refreshed,
                    "harness": decoded.event.harness.rawValue,
                    "state": decoded.event.state.rawValue
                ])

            case .legacySync(let sync):
                let snap = sessionStore.applySync(sync, context: ctx)
                onSnapshotUpdated(snap, now)
                return .json([
                    "ok": true,
                    "synced": sync.entries.count,
                    "handshake_verified": false
                ])

            case .legacyWorkspaceChanged(let ws):
                let snap = sessionStore.applyWorkspaceChanged(ws, context: ctx)
                onSnapshotUpdated(snap, now)
                return .json([
                    "ok": true,
                    "handshake_verified": false
                ])
            }
        }
    }

    private func handleSync(body: Data, provenance: EventProvenance, now: Double, nowMs: Int64) -> StageRouteResponse {
        let obj: [String: Any]
        switch StageRouteValidator.validateSyncBody(body) {
        case .success(let validated):
            obj = validated
        case .failure(let err):
            return .error(err.code, statusCode: err.statusCode, statusText: err.statusText)
        }
        let decodeResult = EventDecoder.decodeObject(
            obj,
            provenance: provenance,
            nowMs: nil,
            fallbackTimestampMs: nowMs
        )
        guard case .success(.legacySync(let sync)) = decodeResult else {
            return .error("invalid_sync_payload", statusCode: 400, statusText: "Bad Request")
        }
        guard sync.source == .orca, !sync.isSimulated else {
            return .error("forbidden_sync_source", statusCode: 403, statusText: "Forbidden")
        }
        let ctx = snapshotContextProvider()
        let snap = sessionStore.applySync(sync, context: ctx)
        onSnapshotUpdated(snap, now)
        return .json([
            "ok": true,
            "synced": sync.entries.count,
            "handshake_verified": false
        ])
    }

    private func handleInteraction(body: Data, now: Double) -> StageRouteResponse {
        let timestamp = InteractionAuditEntry.formatTimestamp(Date(timeIntervalSince1970: now))
        let json: [String: Any]
        switch StageRouteValidator.validateJSONObjectBody(body) {
        case .success(let obj):
            json = obj
        case .failure(let err):
            return .error(err.code, statusCode: err.statusCode, statusText: err.statusText)
        }
        let rawID = json["event_id"] ?? json["eventId"] ?? json["id"]
        let eventId = rawID as? String
        let source = (json["source"] as? String)?.lowercased() ?? "http"
        let cleanSummary = InteractionSummarySanitizer.sanitize((json["summary"] as? String) ?? "")

        func reject(_ reason: String) -> StageRouteResponse {
            interactionAuditBuffer.record(.init(eventId: "", timestamp: timestamp, fromBot: "", toBot: "",
                kind: "", summary: "", source: "", status: .dropped, reason: reason))
            return .error(reason)
        }
        guard json["summon"] == nil else { return reject("unsupported_summon") }
        guard rawID == nil || InteractionAuditEntry.validID(eventId ?? ""),
              json["source"] == nil || json["source"] is String,
              InteractionAuditEntry.validID(source, limit: 48), !source.contains(":") else {
            return reject("invalid_identifier")
        }
        let durationSec = JSONTypeHelper.double(json["durationSec"] ?? json["duration_sec"]) ?? 6.0
        let rawTime = json["occurredAtMs"] ?? json["occurred_at_ms"]
        let occurredAtMs = rawTime.flatMap(JSONTypeHelper.double) ?? (now * 1000).rounded(.down)
        guard rawTime == nil || JSONTypeHelper.double(rawTime) != nil,
              occurredAtMs > 0, occurredAtMs <= now * 1000 + 1000,
              occurredAtMs.rounded() == occurredAtMs else { return reject("invalid_time") }
        guard occurredAtMs + max(0.5, min(60, durationSec)) * 1000 > now * 1000 else {
            return reject("expired")
        }

        guard allowInteractionsProvider() else {
            _ = reject("interactions_disabled")
            return .json(["ok": true, "skipped": "disabled", "handshake_verified": false])
        }
        let from = (json["fromBot"] ?? json["from_bot"]) as? String
        let to = (json["toBot"] ?? json["to_bot"]) as? String
        guard InteractionAuditEntry.validID(from ?? ""), InteractionAuditEntry.validID(to ?? ""),
              let fromBot = BotIdNormalizer.normalizeInteractionEndpoint(from),
              let toBot = BotIdNormalizer.normalizeInteractionEndpoint(to),
              !BotIdNormalizer.areEquivalentInteractionEndpoints(fromBot, toBot) else {
            return reject("invalid_interaction")
        }
        let rawKind = json["kind"] as? String
        let kind: BotInteractionKind
        if json["kind"] != nil {
            guard let rawKind, InteractionAuditEntry.validID(rawKind, limit: 32),
                  let parsed = BotInteractionKind(fuzzy: rawKind) else { return reject("invalid_kind") }
            kind = parsed
        } else {
            kind = .handoff
        }
        let effectiveId = eventId ?? UUID().uuidString
        let scopedID = source + ":" + effectiveId
        func audit(_ status: InteractionAuditStatus, reason: String = "") {
            interactionAuditBuffer.record(.init(eventId: effectiveId, timestamp: timestamp, occurredAtMs: Int64(occurredAtMs),
                fromBot: fromBot, toBot: toBot, kind: kind.rawValue, summary: cleanSummary,
                source: source, status: status, reason: reason))
        }
        if isDuplicateHTTPInteractionId(scopedID) {
            audit(.deduped, reason: "duplicate_event_id")
            return .json(["ok": true, "deduped": true, "kind": kind.rawValue, "handshake_verified": false])
        }
        let rawReplySummary = (json["reply_summary"] ?? json["replySummary"]) as? String
        let replySummary = InteractionSummarySanitizer.sanitize(rawReplySummary, maxLength: StageInteraction.maxReplySummaryLength)
        let ctx = snapshotContextProvider()
        let snap = sessionStore.applyHandoff(
            id: scopedID,
            fromBot: fromBot,
            toBot: toBot,
            kind: kind,
            summary: cleanSummary,
            replySummary: replySummary,
            durationSec: durationSec,
            source: source,
            occurredAtMs: Int64(occurredAtMs),
            context: ctx
        )
        audit(.accepted)
        onSnapshotUpdated(snap, now)
        return .json([
            "ok": true,
            "kind": kind.rawValue,
            "handshake_verified": false
        ])
    }

    private func isDuplicateHTTPInteractionId(_ eventId: String) -> Bool {
        interactionDedupeLock.lock()
        defer { interactionDedupeLock.unlock() }
        guard seenHTTPInteractionIds.insert(eventId).inserted else { return true }
        seenHTTPInteractionOrder.append(eventId)
        if seenHTTPInteractionOrder.count > Self.maxSeenHTTPInteractionIds {
            seenHTTPInteractionIds.remove(seenHTTPInteractionOrder.removeFirst())
        }
        return false
    }

    private func handleBubble(body: Data, now: Double) -> StageRouteResponse {
        let json: [String: Any]
        switch StageRouteValidator.validateJSONObjectBody(body) {
        case .success(let obj):
            json = obj
        case .failure(let err):
            return .error(err.code, statusCode: err.statusCode, statusText: err.statusText)
        }
        guard let rawBot = json["bot"] as? String,
              let target = EntityKeyBridge.petTarget(from: rawBot) else {
            return .error("invalid_bot")
        }
        guard let text = json["text"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error("missing_text")
        }
        let playing = JSONTypeHelper.bool(json["playing"]) ?? false
        let durationSec = JSONTypeHelper.double(json["durationSec"] ?? json["duration_sec"] ?? json["duration_s"])
        let durationMs = durationSec.map { Int64((max(0.5, min(60.0, $0)) * 1000.0).rounded()) }
        let utteranceId = (json["groupId"] ?? json["group_id"]) as? String
        let ctx = snapshotContextProvider()
        // Speech overlay only: never stores transcript text, never executes local TTS commands, never overrides asking.
        let snap = sessionStore.applySpeechOverlay(
            target: target,
            isSpeaking: playing,
            utteranceId: utteranceId,
            durationMs: durationMs,
            context: ctx
        )
        onSnapshotUpdated(snap, now)
        return .json([
            "ok": true,
            "playing": playing,
            "handshake_verified": false
        ])
    }

    // MARK: - Authenticated Adapter Lease Routes

    /// Expires stale adapter leases and removes their owned sessions outside `AdapterRegistry`'s leaf lock.
    @discardableResult
    public func sweepExpiredAdapterLeases(now: Double? = nil) -> [String] {
        let effectiveNow = now ?? nowProvider()
        let nowMs = Int64((effectiveNow * 1000.0).rounded())
        return adapterRegistry.sweepExpiredLeases(nowMs: nowMs) { expiredIds in
            let ctx = snapshotContextProvider()
            _ = sessionStore.removeSessions(harness: .paseo, sessionIds: expiredIds, context: ctx, notify: false)
        }
    }

    private func handleAdaptersRegister(body: Data, now: Double, nowMs: Int64) -> StageRouteResponse {
        let obj: [String: Any]
        switch StageRouteValidator.validateJSONObjectBody(body) {
        case .success(let parsed):
            obj = parsed
        case .failure(let err):
            return .error(err.code, statusCode: err.statusCode, statusText: err.statusText)
        }
        guard let v = JSONTypeHelper.int(obj["v"]), v == 1 else {
            return .error("unsupported_adapter_version", statusCode: 400, statusText: "Bad Request")
        }
        guard let rawSource = obj["source"] as? String,
              let source = EventSource(rawValue: rawSource) else {
            return .error("invalid_field_source", statusCode: 400, statusText: "Bad Request")
        }
        guard let instanceId = obj["instance_id"] as? String else {
            return .error("invalid_field_instance_id", statusCode: 400, statusText: "Bad Request")
        }
        guard let writerNonce = obj["writer_nonce"] as? String else {
            return .error("invalid_field_writer_nonce", statusCode: 400, statusText: "Bad Request")
        }
        let capabilities: [String]
        if let rawCaps = obj["capabilities"] {
            guard let arr = rawCaps as? [String] else {
                return .error("invalid_field_capabilities", statusCode: 400, statusText: "Bad Request")
            }
            capabilities = arr
        } else {
            capabilities = []
        }

        let ctx = snapshotContextProvider()
        var needsSnapshotNotify = false
        let response: StageRouteResponse = adapterRegistry.withSerializedLeaseOperation {
            let (result, expiredIds) = adapterRegistry.register(
                source: source,
                instanceId: instanceId,
                writerNonce: writerNonce,
                capabilities: capabilities,
                nowMs: nowMs
            )
            if !expiredIds.isEmpty {
                _ = sessionStore.removeSessions(harness: .paseo, sessionIds: expiredIds, context: ctx, notify: false)
            }
            switch result {
            case .failure(let err):
                if !expiredIds.isEmpty {
                    needsSnapshotNotify = true
                }
                return .error(err.code, statusCode: err.httpStatus, statusText: err.httpStatusText)
            case .success(let registered):
                needsSnapshotNotify = true
                return .json(registered.jsonObject())
            }
        }
        if needsSnapshotNotify {
            onSnapshotUpdated(sessionStore.snapshot(context: ctx), now)
        }
        return response
    }

    private func handleAdaptersRenew(body: Data, now: Double, nowMs: Int64) -> StageRouteResponse {
        let obj: [String: Any]
        switch StageRouteValidator.validateJSONObjectBody(body) {
        case .success(let parsed):
            obj = parsed
        case .failure(let err):
            return .error(err.code, statusCode: err.statusCode, statusText: err.statusText)
        }
        guard let v = JSONTypeHelper.int(obj["v"]), v == 1 else {
            return .error("unsupported_adapter_version", statusCode: 400, statusText: "Bad Request")
        }
        guard let rawSource = obj["source"] as? String,
              let source = EventSource(rawValue: rawSource) else {
            return .error("invalid_field_source", statusCode: 400, statusText: "Bad Request")
        }
        guard let instanceId = obj["instance_id"] as? String else {
            return .error("invalid_field_instance_id", statusCode: 400, statusText: "Bad Request")
        }
        guard let connectionId = obj["connection_id"] as? String else {
            return .error("missing_connection_id", statusCode: 409, statusText: "Conflict")
        }
        guard let writerNonce = obj["writer_nonce"] as? String else {
            return .error("invalid_field_writer_nonce", statusCode: 400, statusText: "Bad Request")
        }
        let activeSessionIds: [String]
        if let rawIds = obj["active_session_ids"] {
            guard let arr = rawIds as? [String], arr.count <= 512 else {
                return .error("invalid_field_active_session_ids", statusCode: 400, statusText: "Bad Request")
            }
            activeSessionIds = arr
        } else {
            activeSessionIds = []
        }

        var claims: [AdapterClaim] = []
        if let rawClaims = obj["claims"] {
            guard let arr = rawClaims as? [[String: Any]], arr.count <= 512 else {
                return .error("invalid_field_claims", statusCode: 400, statusText: "Bad Request")
            }
            for item in arr {
                guard let sessionId = item["session_id"] as? String,
                      !sessionId.isEmpty, sessionId.count <= StageProtocol.maxIdentifierLength,
                      let agentIdDigest = item["agent_id_digest"] as? String,
                      AdapterTupleDigest.isLowercaseHex64(agentIdDigest),
                      let provider = item["provider"] as? String,
                      AdapterTupleDigest.isValidAdapterProvider(provider),
                      let providerDigest = item["provider_session_digest"] as? String,
                      AdapterTupleDigest.isLowercaseHex64(providerDigest),
                      let certified = JSONTypeHelper.bool(item["certified"]) else {
                    return .error("invalid_field_claims", statusCode: 400, statusText: "Bad Request")
                }
                claims.append(AdapterClaim(
                    sessionId: sessionId,
                    agentIdDigest: agentIdDigest,
                    provider: provider,
                    providerSessionDigest: providerDigest,
                    certified: certified
                ))
            }
        }

        let ctx = snapshotContextProvider()
        var needsSnapshotNotify = false
        let response: StageRouteResponse = adapterRegistry.withSerializedLeaseOperation {
            let (result, expiredIds) = adapterRegistry.renew(
                source: source,
                instanceId: instanceId,
                connectionId: connectionId,
                writerNonce: writerNonce,
                activeSessionIds: activeSessionIds,
                claims: claims,
                nowMs: nowMs
            )
            if !expiredIds.isEmpty {
                _ = sessionStore.removeSessions(harness: .paseo, sessionIds: expiredIds, context: ctx, notify: false)
            }
            switch result {
            case .failure(let err):
                if !expiredIds.isEmpty {
                    needsSnapshotNotify = true
                }
                return .error(err.code, statusCode: err.httpStatus, statusText: err.httpStatusText)
            case .success(let renewed):
                var reconciledDropped = 0
                if !renewed.droppedSessionIds.isEmpty {
                    // Only reclaim abandoned non-terminal sessions during renew; leave fresh
                    // `done`/`failed` terminal records to expire naturally via their store TTL (6s/12s),
                    // keeping their lease ownership intact until TTL expiry or explicit release.
                    let outcome = sessionStore.removeSessionsDetailed(
                        harness: .paseo,
                        sessionIds: renewed.droppedSessionIds,
                        context: ctx,
                        notify: false,
                        preserveTerminal: true
                    )
                    reconciledDropped = outcome.removedIds.count
                    let preservedSet = Set(outcome.preservedTerminalIds)
                    let ownershipToClear = renewed.droppedSessionIds.filter { !preservedSet.contains($0) }
                    adapterRegistry.finalizeRenewDroppedSessions(
                        connectionId: renewed.connectionId,
                        removedIds: ownershipToClear
                    )
                    if outcome.removedCount > 0 {
                        needsSnapshotNotify = true
                    }
                }
                if !expiredIds.isEmpty {
                    needsSnapshotNotify = true
                }
                var payload = renewed.jsonObject()
                payload["reconciled_dropped"] = reconciledDropped
                return .json(payload)
            }
        }
        if needsSnapshotNotify {
            onSnapshotUpdated(sessionStore.snapshot(context: ctx), now)
        }
        return response
    }

    private func handleAdaptersRelease(body: Data, now: Double, nowMs: Int64) -> StageRouteResponse {
        let obj: [String: Any]
        switch StageRouteValidator.validateJSONObjectBody(body) {
        case .success(let parsed):
            obj = parsed
        case .failure(let err):
            return .error(err.code, statusCode: err.statusCode, statusText: err.statusText)
        }
        guard let v = JSONTypeHelper.int(obj["v"]), v == 1 else {
            return .error("unsupported_adapter_version", statusCode: 400, statusText: "Bad Request")
        }
        guard let rawSource = obj["source"] as? String,
              let source = EventSource(rawValue: rawSource) else {
            return .error("invalid_field_source", statusCode: 400, statusText: "Bad Request")
        }
        guard let instanceId = obj["instance_id"] as? String else {
            return .error("invalid_field_instance_id", statusCode: 400, statusText: "Bad Request")
        }
        guard let connectionId = obj["connection_id"] as? String else {
            return .error("missing_connection_id", statusCode: 409, statusText: "Conflict")
        }
        guard let writerNonce = obj["writer_nonce"] as? String else {
            return .error("invalid_field_writer_nonce", statusCode: 400, statusText: "Bad Request")
        }

        let ctx = snapshotContextProvider()
        var needsSnapshotNotify = false
        let response: StageRouteResponse = adapterRegistry.withSerializedLeaseOperation {
            let (result, expiredIds) = adapterRegistry.release(
                source: source,
                instanceId: instanceId,
                connectionId: connectionId,
                writerNonce: writerNonce,
                nowMs: nowMs
            )
            if !expiredIds.isEmpty {
                _ = sessionStore.removeSessions(harness: .paseo, sessionIds: expiredIds, context: ctx, notify: false)
            }
            switch result {
            case .failure(let err):
                if !expiredIds.isEmpty {
                    needsSnapshotNotify = true
                }
                return .error(err.code, statusCode: err.httpStatus, statusText: err.httpStatusText)
            case .success(let released):
                if !released.clearedSessionIds.isEmpty {
                    _ = sessionStore.removeSessions(
                        harness: .paseo,
                        sessionIds: released.clearedSessionIds,
                        context: ctx,
                        notify: false
                    )
                }
                needsSnapshotNotify = true
                return .json(released.jsonObject())
            }
        }
        if needsSnapshotNotify {
            onSnapshotUpdated(sessionStore.snapshot(context: ctx), now)
        }
        return response
    }

    private static func rejectCode(for reason: SessionRejectReason) -> String {
        switch reason {
        case .decodeError(let e): return e.description
        case .validationError: return "validation_failed"
        case .duplicateEventId: return "duplicate_event_id"
        case .duplicateFingerprint: return "duplicate_fingerprint"
        case .futureTimestamp: return "future_timestamp"
        case .expiredOnIngest: return "expired_on_ingest"
        case .outOfOrderSeq: return "out_of_order_seq"
        case .lateEvent: return "late_event"
        case .oldTurnEnded: return "old_turn_ended"
        case .terminalResurrection: return "terminal_resurrection"
        case .capacityExceeded: return "capacity_exceeded"
        case .disconnected: return "disconnected"
        case .missingConnectionId: return "missing_connection_id"
        case .mismatchedConnectionId: return "mismatched_connection_id"
        case .supersededConnectionId: return "superseded_connection_id"
        case .preHookTimestamp: return "pre_hook_timestamp"
        case .unverifiedEvent: return "unverified_event"
        }
    }

    private static func rejectHTTPStatus(for reason: SessionRejectReason) -> Int {
        switch reason {
        case .capacityExceeded: return 429
        case .disconnected, .missingConnectionId, .mismatchedConnectionId, .supersededConnectionId, .preHookTimestamp, .unverifiedEvent:
            return 409
        case .duplicateEventId, .duplicateFingerprint, .outOfOrderSeq, .lateEvent, .oldTurnEnded, .terminalResurrection:
            return 200
        case .decodeError, .validationError, .futureTimestamp, .expiredOnIngest:
            return 400
        }
    }

    private static func rejectHTTPStatusText(for reason: SessionRejectReason) -> String {
        switch rejectHTTPStatus(for: reason) {
        case 200: return "OK"
        case 409: return "Conflict"
        case 429: return "Too Many Requests"
        default: return "Bad Request"
        }
    }
}
