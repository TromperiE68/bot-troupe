import CoreFoundation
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
        ensurePrivateDirectory(fileURL.deletingLastPathComponent())
        do {
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: fileURL.path
            )
            return true
        } catch {
            return false
        }
    }

    public static func hardenExistingFile(_ fileURL: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: fileURL.path)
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
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 32, trimmed.count <= 256 else { return nil }
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF-_")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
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
        guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            return .error(statusCode: 400, statusText: "Bad Request", code: "invalid_request_line")
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        var parsedContentLength: Int? = nil

        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .error(statusCode: 400, statusText: "Bad Request", code: "malformed_header")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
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

public struct HTTPErrorDetail: Equatable, Sendable {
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

        // 4. Write endpoints (POST, PUT, PATCH, DELETE) require application/json and valid auth token
        if request.method == "POST" || request.method == "PUT" || request.method == "PATCH" || request.method == "DELETE" {
            guard let rawContentType = request.header("content-type") else {
                return HTTPErrorDetail(statusCode: 415, statusText: "Unsupported Media Type", code: "unsupported_media_type")
            }
            let mediaType = rawContentType
                .split(separator: ";", maxSplits: 1)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            guard mediaType == "application/json" else {
                return HTTPErrorDetail(statusCode: 415, statusText: "Unsupported Media Type", code: "unsupported_media_type")
            }

            guard let supplied = extractToken(from: request),
                  !expectedToken.isEmpty,
                  AuthTokenManager.constantTimeEqual(supplied, expectedToken) else {
                return HTTPErrorDetail(statusCode: 401, statusText: "Unauthorized", code: "unauthorized")
            }
        }

        return nil
    }

    public static func isAllowedOrigin(_ rawOrigin: String) -> Bool {
        let lower = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "null" { return false }
        if lower.hasPrefix("orca://") || lower.hasPrefix("app://") {
            return true
        }
        guard let url = URL(string: lower),
              let scheme = url.scheme,
              (scheme == "http" || scheme == "https"),
              let host = url.host else {
            return false
        }
        return LoopbackURLValidator.isLoopbackHost(host)
    }

    public static func extractToken(from request: ParsedHTTPRequest) -> String? {
        if let headerToken = request.header("x-orca-pet-token")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !headerToken.isEmpty {
            return headerToken
        }
        if let auth = request.header("authorization")?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let prefix = "bearer "
            if auth.lowercased().hasPrefix(prefix) {
                let token = String(auth.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return token.isEmpty ? nil : token
            }
        }
        return nil
    }
}
