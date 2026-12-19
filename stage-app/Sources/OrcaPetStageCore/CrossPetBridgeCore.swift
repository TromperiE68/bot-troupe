import Darwin
import Foundation

/// Read-only, symlink-safe parser for optional CrossPet state files (`<char>-state.json` / `<char>@<client>-state.json`).
/// Zero network access and zero writes; strictly enforces regular files, size limits, mtime freshness, and internal `ts` freshness.
public enum CrossPetBridgeCore {
    public static let maxFileBytes: Int = 65_536
    public static let maxFilesPerScan: Int = 64
    public static let maxFileAgeSec: Double = 600.0
    public static let maxPayloadAgeSec: Double = 30.0
    public static let maxFutureSkewSec: Double = 5.0
    public static let stateFileSuffix: String = "-state.json"

    /// Scans `directoryPath` non-recursively using `dirfd` + `openat(..., O_NOFOLLOW)` and owner `st_uid == getuid()`
    /// checks to prevent `/tmp` multi-user poisoning and symlink TOCTOU races.
    public static func scanDirectory(
        at directoryPath: String,
        now: Double = Date().timeIntervalSince1970
    ) -> [CrossPetParsedEvent] {
        let trimmed = directoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard let dirFD = openOwnedNonSymlinkDirectory(at: expanded) else {
            return []
        }
        defer { close(dirFD) }

        guard let dirHandle = fdopendir(dup(dirFD)) else {
            return []
        }
        defer { closedir(dirHandle) }

        var candidates: [String] = []
        while let entryPtr = readdir(dirHandle) {
            var entry = entryPtr.pointee
            let fileName = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            guard fileName.hasSuffix(stateFileSuffix),
                  !fileName.hasPrefix("."),
                  !fileName.contains("/"),
                  !fileName.contains("\\") else {
                continue
            }
            candidates.append(fileName)
            if candidates.count >= maxFilesPerScan {
                break
            }
        }

        var events: [CrossPetParsedEvent] = []
        for fileName in candidates.sorted() {
            guard let data = readSafeRegularFileAt(dirFD: dirFD, fileName: fileName, now: now) else {
                continue
            }
            if let event = parseStateJSON(data: data, fileName: fileName, now: now) {
                events.append(event)
            }
        }
        return events
    }

    /// Opens a directory descriptor without following a symlink at the target component and verifies
    /// it is a real directory owned by the current user (`st_uid == getuid()`).
    public static func openOwnedNonSymlinkDirectory(at path: String) -> Int32? {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid() else {
            close(fd)
            return nil
        }
        return fd
    }

    public static func isNonSymlinkDirectory(at path: String) -> Bool {
        guard let fd = openOwnedNonSymlinkDirectory(at: path) else { return false }
        close(fd)
        return true
    }

    /// Opens a regular file relative to `dirFD` without following symlinks (`O_NOFOLLOW`),
    /// verifies `st_uid == getuid()`, regular file type, size limit, and mtime freshness.
    public static func readSafeRegularFileAt(dirFD: Int32, fileName: String, now: Double) -> Data? {
        let fd = fileName.withCString { cName in
            openat(dirFD, cName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return readValidatedFileDescriptor(fd, now: now)
    }

    /// Opens a regular file without following symlinks (`O_NOFOLLOW`), validates `fstat` type/owner/size/mtime,
    /// and reads at most `maxFileBytes + 1` bytes.
    public static func readSafeRegularFile(at path: String, now: Double) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return readValidatedFileDescriptor(fd, now: now)
    }

    private static func readValidatedFileDescriptor(_ fd: Int32, now: Double) -> Data? {
        var fst = stat()
        guard fstat(fd, &fst) == 0 else { return nil }
        guard (fst.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard fst.st_uid == getuid() else { return nil }
        guard fst.st_size > 0, fst.st_size <= off_t(maxFileBytes) else { return nil }

        let mtime = Double(fst.st_mtimespec.tv_sec) + Double(fst.st_mtimespec.tv_nsec) / 1_000_000_000.0
        if (now - mtime) > maxFileAgeSec || (mtime - now) > maxFutureSkewSec * 12.0 {
            return nil
        }

        let expectedSize = Int(fst.st_size)
        let capacity = maxFileBytes + 1
        var buffer = [UInt8](repeating: 0, count: capacity)
        var totalRead = 0
        while totalRead < capacity {
            let remaining = capacity - totalRead
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: totalRead), remaining)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            totalRead += n
        }
        guard totalRead > 0, totalRead <= maxFileBytes, totalRead <= expectedSize + 1 else {
            return nil
        }
        return Data(buffer[0..<totalRead])
    }

    /// Parses `<char>-state.json` or `<char>@<client>-state.json` JSON data into a normalized `CrossPetParsedEvent`.
    public static func parseStateJSON(
        data: Data,
        fileName: String,
        now: Double = Date().timeIntervalSince1970
    ) -> CrossPetParsedEvent? {
        guard data.count <= maxFileBytes,
              let identity = parseFileName(fileName),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        guard let rawTs = extractEpochSeconds(obj["ts"] ?? obj["timestamp"]) else {
            return nil
        }
        if (now - rawTs) > maxPayloadAgeSec || (rawTs - now) > maxFutureSkewSec {
            return nil
        }

        let rawPose = (obj["pose"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawState = (obj["state"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTool = (obj["tool"] ?? obj["tool_name"] ?? obj["toolName"]) as? String
        let cleanTool = rawTool?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolName = (cleanTool?.isEmpty == false) ? cleanTool : nil

        let mapped = mapPose(rawPose, fallbackState: rawState, toolName: toolName)
        guard let (state, activity) = mapped else {
            return nil
        }

        let rawAsyncAsk = extractEpochSeconds(obj["async_ask_ts"] ?? obj["asyncAskTs"])
        let asyncAskTs: Double? = {
            guard let ts = rawAsyncAsk else { return nil }
            if (ts - now) > maxFutureSkewSec { return nil }
            return ts
        }()

        let rawClient = (obj["client"] as? String).flatMap { BotIdNormalizer.normalize($0) }
        let client = rawClient ?? identity.client
        let sourceLabel = client.map { "crosspet:\($0)" } ?? "crosspet"
        let rawMsg = (obj["message"] ?? obj["summary"]) as? String
        let cleanMsg = StageInteraction.sanitizeSummary(rawMsg, maxLength: 80)
        let message = cleanMsg.isEmpty ? nil : cleanMsg

        let botId = client.map { "\(identity.character)-\($0)" }
            .flatMap { BotIdNormalizer.normalize($0) }
            ?? identity.character

        return CrossPetParsedEvent(
            botId: botId,
            character: identity.character,
            client: client,
            sourceLabel: sourceLabel,
            state: state,
            activity: activity,
            toolName: toolName,
            asyncAskTs: asyncAskTs,
            timestamp: rawTs,
            fileName: fileName,
            message: message
        )
    }

    /// Parses `<char>-state.json` or `<char>@<client>-state.json`.
    public static func parseFileName(_ fileName: String) -> (character: String, client: String?)? {
        guard fileName.hasSuffix(stateFileSuffix) else { return nil }
        let stem = String(fileName.dropLast(stateFileSuffix.count))
        guard !stem.isEmpty else { return nil }

        let parts = stem.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let character = BotIdNormalizer.normalize(String(parts[0])) else {
            return nil
        }
        if parts.count == 2 {
            guard let client = BotIdNormalizer.normalize(String(parts[1])) else {
                return nil
            }
            return (character, client)
        }
        return (character, nil)
    }

    /// Maps CrossPet pose names to `(AgentEventState, BotActivityKind?)`.
    public static func mapPose(
        _ pose: String?,
        fallbackState: String? = nil,
        toolName: String? = nil
    ) -> (AgentEventState, BotActivityKind?)? {
        if let pose, !pose.isEmpty {
            let norm = pose
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")
            switch norm {
            case "idle", "sleep", "sleeping", "rest", "resting", "standby":
                return (.idle, nil)
            case "thinking", "reasoning", "plan", "planning", "delegating", "subagent":
                return (.working, .thinking)
            case "reading", "read", "inspect", "grep", "glob", "view":
                return (.working, .reading)
            case "coding", "writing", "write", "edit", "patch", "drawing", "draw":
                return (.working, .coding)
            case "running", "running_cmd", "run", "bash", "shell", "exec", "command", "terminal":
                return (.working, .running_cmd)
            case "searching", "search", "web", "browse", "fetch":
                return (.working, .searching)
            case "compacting", "compact", "compress":
                return (.working, .compacting)
            case "asking", "ask", "permission", "elicitation", "question", "approval":
                return (.waiting, .asking)
            case "waiting", "blocked", "paused":
                return (.waiting, nil)
            case "proud", "big_task", "celebrate", "victory":
                return (.done, .proud)
            case "done", "complete", "completed", "success", "finish", "finished":
                return (.done, nil)
            case "failed", "failure", "error", "crash":
                return (.failed, nil)
            case "working", "active":
                return (.working, BotActivityKind.classify(toolName: toolName))
            default:
                if let activity = BotActivityKind(fuzzy: norm) {
                    switch activity {
                    case .asking: return (.waiting, .asking)
                    case .proud: return (.done, .proud)
                    default: return (.working, activity)
                    }
                }
            }
        }

        if let fallbackState, let parsed = AgentEventState(fuzzy: fallbackState) {
            switch parsed {
            case .asking:
                return (.waiting, .asking)
            case .working:
                return (.working, BotActivityKind.classify(toolName: toolName))
            case .done:
                return (.done, nil)
            default:
                return (parsed, nil)
            }
        }

        if let toolActivity = BotActivityKind.classify(toolName: toolName) {
            return (toolActivity == .asking ? .waiting : .working, toolActivity)
        }
        return nil
    }

    private static func extractEpochSeconds(_ raw: Any?) -> Double? {
        guard let value = JSONTypeHelper.double(raw), value > 0 else {
            return nil
        }
        // Normalize millisecond epochs into seconds.
        return value > 1_000_000_000_000.0 ? (value / 1000.0) : value
    }
}
