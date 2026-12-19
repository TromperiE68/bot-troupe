import Foundation

// MARK: - Fine-Grained Bot Activity Kinds (Contract §1.1)

public enum BotActivityKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case thinking = "thinking"
    case reading = "reading"
    case coding = "coding"
    case running_cmd = "running_cmd"
    case searching = "searching"
    case compacting = "compacting"
    case asking = "asking"
    case proud = "proud"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        let norm = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        guard !norm.isEmpty else { return nil }

        switch norm {
        case "thinking", "reasoning", "delegating", "subagent":
            self = .thinking
        case "reading", "read", "inspect", "grep", "glob", "view":
            self = .reading
        case "coding", "writing", "write", "edit", "patch", "drawing", "draw":
            self = .coding
        case "running_cmd", "running", "run", "bash", "shell", "exec", "command", "terminal":
            self = .running_cmd
        case "searching", "search", "web", "browse", "fetch":
            self = .searching
        case "compacting", "compact", "compress":
            self = .compacting
        case "asking", "ask", "permission", "elicitation", "question", "approval":
            self = .asking
        case "proud", "big_task", "celebrate", "victory":
            self = .proud
        default:
            return nil
        }
    }

    /// Maps tool names from Claude Code, Codex, Antigravity, Cursor, OpenCode, Gemini CLI, and DeepSeek Harness
    /// into a fine-grained `BotActivityKind`.
    public static func classify(toolName raw: String?) -> BotActivityKind? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if let direct = BotActivityKind(fuzzy: trimmed) {
            return direct
        }

        let norm = trimmed
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: ".", with: "_")
            .replacingOccurrences(of: " ", with: "_")

        switch norm {
        case "askuserquestion", "ask_user_question", "ask_question", "request_permission",
             "permission_request", "elicitation", "confirm":
            return .asking
        case "compact", "compacting", "compress_context", "summarize_context", "context_compact":
            return .compacting
        case "web_search", "websearch", "search_web", "web_fetch", "webfetch", "fetch_url",
             "read_url", "read_url_content", "google_search", "browser", "browse", "open_url", "navigate":
            return .searching
        case "grep", "grep_search", "ripgrep", "rg", "glob", "find_by_name", "codebase_search",
             "read_file", "view_file", "view_file_outline", "view_code_item", "list_dir",
             "ls", "cat", "read_resource", "list_resources", "file_search":
            return .reading
        case "edit_file", "write_file", "write_to_file", "replace_file_content",
             "multi_replace_file_content", "apply_patch", "multiedit", "notebookedit",
             "create_file", "delete_file", "str_replace", "str_replace_editor":
            return .coding
        case "run_command", "exec_command", "execute_command", "command_status",
             "send_command_input", "powershell", "cmd", "manage_task":
            return .running_cmd
        case "task", "agent", "invoke_subagent", "spawn_agent", "delegate_task",
             "sequential_thinking", "todowrite", "todo_write", "plan":
            return .thinking
        default:
            break
        }

        // Ordered fallback matching so code search (grep/codebase_search) maps to `.reading`, not `.searching`.
        if norm.contains("ask") || norm.contains("permission") || norm.contains("elicitation") || norm.contains("approval") {
            return .asking
        }
        if norm.contains("compact") || norm.contains("compress") {
            return .compacting
        }
        if norm.contains("grep") || norm.contains("glob") || norm.contains("codebase_search")
            || norm.contains("read_file") || norm.contains("view_file") || norm.contains("list_dir")
            || norm.contains("find_by_name") {
            return .reading
        }
        if norm.contains("web") || norm.contains("fetch") || norm.contains("browse")
            || norm.contains("browser") || norm.contains("search_web") || norm.contains("url") {
            return .searching
        }
        if norm.contains("edit") || norm.contains("write") || norm.contains("patch") || norm.contains("replace") {
            return .coding
        }
        if norm.contains("bash") || norm.contains("shell") || norm.contains("command")
            || norm.contains("exec") || norm.contains("terminal") {
            return .running_cmd
        }
        if norm.contains("subagent") || norm.contains("delegate") || norm.contains("think") || norm.contains("reason") {
            return .thinking
        }
        if norm.contains("read") || norm.contains("view") || norm.contains("inspect") {
            return .reading
        }
        return nil
    }
}

// MARK: - Cross-Bot Interaction Kinds & Models (Contract §1.2 & §2.2)

public enum BotInteractionKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case handoff = "handoff"
    case question = "question"
    case reply = "reply"
    case dispatch = "dispatch"
    case worker_done = "worker_done"
    case collab = "collab"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        let norm = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        guard !norm.isEmpty else { return nil }

        switch norm {
        case "handoff", "handover", "transfer":
            self = .handoff
        case "question", "ask", "query":
            self = .question
        case "reply", "answer", "response", "respond":
            self = .reply
        case "dispatch", "delegate", "assign", "worker_start":
            self = .dispatch
        case "worker_done", "done", "report", "finish", "complete", "completed":
            self = .worker_done
        case "collab", "collaboration", "collaborate", "nod":
            self = .collab
        default:
            return nil
        }
    }

    public func defaultFromLabel(language: StageLanguage) -> String {
        switch self {
        case .handoff: return language == .zh ? "交接给你。" : "Handing off."
        case .question: return language == .zh ? "问个问题。" : "Quick question."
        case .reply: return language == .zh ? "回复一下。" : "Replying."
        case .dispatch: return language == .zh ? "派个活。" : "Dispatching task."
        case .worker_done: return language == .zh ? "交差啦。" : "Task done."
        case .collab: return ""
        }
    }

    public func defaultToReplyLabel(language: StageLanguage) -> String {
        switch self {
        case .handoff: return language == .zh ? "收到，接手。" : "Got it."
        case .question: return language == .zh ? "我看一下。" : "Checking."
        case .reply: return language == .zh ? "收到。" : "Noted."
        case .dispatch: return language == .zh ? "开始处理。" : "On it."
        case .worker_done: return language == .zh ? "收到，辛苦。" : "Received."
        case .collab: return ""
        }
    }
}

public enum PeekEdge: String, Codable, Equatable, Hashable, Sendable {
    case none = "none"
    case left = "left"
    case right = "right"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "none", "", "off": self = .none
        case "left": self = .left
        case "right": self = .right
        default: return nil
        }
    }
}

public struct StageInteraction: Codable, Equatable, Sendable {
    public static let maxSummaryLength: Int = 80

    public let id: String
    public let fromBot: String
    public let toBot: String
    public let kind: BotInteractionKind
    public let summary: String
    public let startedAt: Double
    public let expiresAt: Double
    public let source: String

    public init(
        id: String,
        fromBot: String,
        toBot: String,
        kind: BotInteractionKind,
        summary: String,
        startedAt: Double,
        expiresAt: Double,
        source: String
    ) {
        self.id = id
        self.fromBot = fromBot
        self.toBot = toBot
        self.kind = kind
        self.summary = Self.sanitizeSummary(summary)
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.source = source
    }

    /// Strips newlines and control characters, collapses repeated whitespace, and truncates to `maxLength` characters.
    public static func sanitizeSummary(_ raw: String?, maxLength: Int = maxSummaryLength) -> String {
        guard let raw, maxLength > 0 else { return "" }
        var filtered = ""
        filtered.reserveCapacity(min(raw.count, maxLength * 2))
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x0D || v == 0x09 {
                filtered.append(" ")
            } else if v < 0x20 || v == 0x7F {
                continue
            } else {
                filtered.unicodeScalars.append(scalar)
            }
        }
        let collapsed = filtered
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxLength else { return collapsed }
        if maxLength == 1 {
            return "…"
        }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }

    public func jsonObject() -> [String: Any] {
        [
            "id": id,
            "from_bot": fromBot,
            "to_bot": toBot,
            "kind": kind.rawValue,
            "summary": summary,
            "started_at": startedAt,
            "expires_at": expiresAt
        ]
    }
}

// MARK: - Native Sound Alerts

public enum SoundAlertKind: String, Codable, Equatable, Sendable {
    case asking
    case done
}

public struct SoundAlertEvent: Equatable, Sendable {
    public let kind: SoundAlertKind
    public let dedupeKey: String
    public let timestamp: Date
    public let botId: String?

    public init(kind: SoundAlertKind, dedupeKey: String, timestamp: Date, botId: String? = nil) {
        self.kind = kind
        self.dedupeKey = dedupeKey
        self.timestamp = timestamp
        self.botId = botId
    }
}

// MARK: - CrossPet Bridge Normalized Output

public struct CrossPetParsedEvent: Equatable, Sendable {
    public let botId: String
    public let character: String
    public let client: String?
    public let sourceLabel: String
    public let state: AgentEventState
    public let activity: BotActivityKind?
    public let toolName: String?
    public let asyncAskTs: Double?
    public let timestamp: Double
    public let fileName: String
    public let message: String?

    public init(
        botId: String,
        character: String,
        client: String?,
        sourceLabel: String,
        state: AgentEventState,
        activity: BotActivityKind?,
        toolName: String?,
        asyncAskTs: Double?,
        timestamp: Double,
        fileName: String,
        message: String? = nil
    ) {
        self.botId = botId
        self.character = character
        self.client = client
        self.sourceLabel = sourceLabel
        self.state = state
        self.activity = activity
        self.toolName = toolName
        self.asyncAskTs = asyncAskTs
        self.timestamp = timestamp
        self.fileName = fileName
        self.message = message
    }
}
