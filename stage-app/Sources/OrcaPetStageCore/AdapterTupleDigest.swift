import CryptoKit
import Foundation
import Security

// MARK: - Canonical Tuple Encoding & HMAC-SHA256 Keyed Digest

/// Cross-language deterministic tuple encoding and HMAC-SHA256 digest matching the
/// Bot Troupe x Paseo Phase 1 wire contract (`hmac-sha256-tuple-v1`).
///
/// Exact algorithm:
/// ```
/// canonicalTuple(parts):
///   For each string s in parts (exact UTF-8 bytes, preserve case & punctuation):
///     segment = UTF8(String(byteLength(UTF8(s)))) + ":" + UTF8(s)
///   Join segments with single 0x00 byte.
///
/// hmacHex(key, parts):
///   lowercaseHex(HMAC-SHA256(UTF8(key), canonicalTuple(parts)))
/// ```
public enum AdapterTupleDigest {
    public static let matchingAlgorithm = "hmac-sha256-tuple-v1"

    public static func canonicalTuple(_ parts: [String]) -> Data {
        var out = Data()
        for (index, part) in parts.enumerated() {
            if index > 0 {
                out.append(0x00)
            }
            let utf8 = Data(part.utf8)
            out.append(contentsOf: String(utf8.count).utf8)
            out.append(0x3A) // ':'
            out.append(utf8)
        }
        return out
    }

    public static func hmacHex(key: String, parts: [String]) -> String {
        let symKey = SymmetricKey(data: Data(key.utf8))
        let message = canonicalTuple(parts)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symKey)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// Canonicalizes provider strings for `provider_session_digest` and overlap arbitration.
    public static func canonicalProvider(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch trimmed {
        case "claude", "claude-code":
            return "claude-code"
        case "codex":
            return "codex"
        case "opencode":
            return "opencode"
        case "cursor":
            return "cursor"
        case "gemini", "gemini-cli":
            return "gemini-cli"
        case "deepseek", "deepseek-harness":
            return "deepseek-harness"
        case "antigravity":
            return "antigravity"
        default:
            return trimmed
        }
    }

    public static func sessionId(
        profileKey: String,
        instanceId: String,
        serverId: String,
        agentId: String
    ) -> String {
        let hex = hmacHex(key: profileKey, parts: ["session", instanceId, serverId, agentId])
        return "paseo_s_\(hex.prefix(32))"
    }

    public static func turnId(
        profileKey: String,
        sessionId: String,
        nativeTurnIdOrGeneration: String
    ) -> String {
        let hex = hmacHex(key: profileKey, parts: ["turn", sessionId, nativeTurnIdOrGeneration])
        return "paseo_t_\(hex.prefix(32))"
    }

    public static func eventId(
        profileKey: String,
        sessionId: String,
        turnId: String,
        transition: String,
        ordinal: Int
    ) -> String {
        let hex = hmacHex(key: profileKey, parts: ["event", sessionId, turnId, transition, String(ordinal)])
        return "paseo_e_\(hex.prefix(32))"
    }

    public static func agentIdDigest(
        matchingKey: String,
        instanceId: String,
        serverId: String,
        agentId: String
    ) -> String {
        hmacHex(key: matchingKey, parts: ["paseo-agent", instanceId, serverId, agentId])
    }

    public static func providerSessionDigest(
        matchingKey: String,
        provider: String,
        rawProviderSessionId: String
    ) -> String {
        hmacHex(
            key: matchingKey,
            parts: ["provider-session", canonicalProvider(provider), rawProviderSessionId]
        )
    }

    public static func isLowercaseHex64(_ value: String) -> Bool {
        isLowercaseHex(value.utf8, expectedLength: 64)
    }

    public static func isValidPaseoSessionId(_ value: String) -> Bool {
        isCanonicalPaseoId(value, prefix: "paseo_s_")
    }

    public static func isValidPaseoTurnId(_ value: String) -> Bool {
        isCanonicalPaseoId(value, prefix: "paseo_t_")
    }

    public static func isValidPaseoEventId(_ value: String) -> Bool {
        isCanonicalPaseoId(value, prefix: "paseo_e_")
    }

    private static func isCanonicalPaseoId(_ value: String, prefix: StaticString) -> Bool {
        let utf8 = value.utf8
        let prefixCount = prefix.utf8CodeUnitCount
        guard utf8.count == prefixCount + 32 else { return false }
        let matchedPrefix = prefix.withUTF8Buffer { prefBuf in
            var idx = utf8.startIndex
            for i in 0..<prefBuf.count {
                if utf8[idx] != prefBuf[i] { return false }
                idx = utf8.index(after: idx)
            }
            return true
        }
        guard matchedPrefix else { return false }
        let suffixStart = utf8.index(utf8.startIndex, offsetBy: prefixCount)
        return isLowercaseHex(utf8[suffixStart...], expectedLength: 32)
    }

    private static func isLowercaseHex<S: Collection>(_ bytes: S, expectedLength: Int) -> Bool where S.Element == UInt8 {
        guard bytes.count == expectedLength else { return false }
        for b in bytes {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isLowerHex = (b >= 0x61 && b <= 0x66)
            if !(isDigit || isLowerHex) {
                return false
            }
        }
        return true
    }

    public static func isValidAdapterProvider(_ value: String) -> Bool {
        let count = value.utf8.count
        guard count >= 1 && count <= 48 else { return false }
        for b in value.utf8 {
            let isLowerAlpha = (b >= 0x61 && b <= 0x7A)
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isAllowedPunct = (b == 0x5F || b == 0x2D) // '_' or '-'
            if !(isLowerAlpha || isDigit || isAllowedPunct) {
                return false
            }
        }
        return true
    }

    public static func isValidInstanceId(_ value: String) -> Bool {
        let count = value.utf8.count
        guard count >= 1 && count <= StageProtocol.maxIdentifierLength else { return false }
        for b in value.utf8 {
            if b <= 0x20 || b >= 0x7F {
                return false
            }
        }
        return true
    }

    public static func isValidWriterNonce(_ value: String) -> Bool {
        let count = value.utf8.count
        guard count >= 16 && count <= 128 else { return false }
        for b in value.utf8 {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isLowerHex = (b >= 0x61 && b <= 0x66)
            let isUpperHex = (b >= 0x41 && b <= 0x46)
            if !(isDigit || isLowerHex || isUpperHex) {
                return false
            }
        }
        return true
    }

    public static func randomHex(bytes: Int) -> String {
        var buf = [UInt8](repeating: 0, count: max(1, bytes))
        let rc = SecRandomCopyBytes(kSecRandomDefault, buf.count, &buf)
        if rc != errSecSuccess {
            let fallback = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            return String(fallback.prefix(buf.count * 2))
        }
        return buf.map { String(format: "%02x", $0) }.joined()
    }
}
