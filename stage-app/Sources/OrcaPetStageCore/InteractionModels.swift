import Foundation

// MARK: - Fine-Grained Bot Activity Kinds (Contract §1.1)

public enum BotActivityKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case thinking = "thinking"
    case reading = "reading"
    case coding = "coding"
    case running_cmd = "running_cmd"
    case running = "running"
    case searching = "searching"
    case compacting = "compacting"
    case asking = "asking"
    case proud = "proud"

    public init?(fuzzy raw: String?) {
        guard let raw else { return nil }
        let norm = Self.normalizeFuzzyToken(raw)
        guard !norm.isEmpty else { return nil }

        switch norm {
        case "thinking", "reasoning", "delegating", "subagent":
            self = .thinking
        case "reading", "read", "inspect", "grep", "glob", "view":
            self = .reading
        case "coding", "writing", "write", "edit", "patch", "drawing", "draw":
            self = .coding
        case "running", "batch", "executing", "codemode", "processing":
            self = .running
        case "running_cmd", "run", "bash", "shell", "exec", "command", "terminal":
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

    private static func normalizeFuzzyToken(_ raw: String) -> String {
        let stripped = raw.unicodeScalars.filter { !BasenameSanitizer.isUnsafeControlScalar($0) }
        return String(String.UnicodeScalarView(stripped))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    /// Normalizes a tool name identically to the Orca TS plugin `normalizeToolLookup`:
    /// 1) lowercase, trim, strip control/bidi chars;
    /// 2) strip up to the last `:` prefix (e.g. `default_api:read` -> `read`);
    /// 3) strip up to the last `.` prefix (e.g. `functions.exec_command` -> `exec_command`);
    /// 4) replace `-`/space with `_`, then strip up to the last `__` prefix (e.g. `mcp__orca__ask` -> `ask`).
    public static func normalizeToolLookup(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = raw.unicodeScalars.filter { !BasenameSanitizer.isUnsafeControlScalar($0) }
        var token = String(String.UnicodeScalarView(stripped))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !token.isEmpty else { return nil }

        if let colon = token.lastIndex(of: ":") {
            token = String(token[token.index(after: colon)...])
        }
        if let dot = token.lastIndex(of: ".") {
            token = String(token[token.index(after: dot)...])
        }
        token = token
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        if let range = token.range(of: "__", options: .backwards) {
            token = String(token[range.upperBound...])
        }
        let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Maps tool names from Claude Code, Codex, Antigravity, Cursor, OpenCode, Gemini CLI, Pi, and DeepSeek Harness
    /// into a fine-grained `BotActivityKind` aligned 1:1 with `plugin/src/activity-classifier.ts`.
    public static func classify(toolName raw: String?) -> BotActivityKind? {
        guard let leaf = normalizeToolLookup(raw) else { return nil }
        if let direct = BotActivityKind(fuzzy: leaf) {
            return direct
        }

        switch leaf {
        case "askuserquestion", "ask_user_question", "ask_question", "ask_user",
             "request_user_input", "notify_user", "question", "permission",
             "clarify", "exit_plan_mode", "elicitation", "request_approval",
             "request_permission", "permission_request", "confirm":
            return .asking
        case "compact", "compacting", "compress", "compress_context",
             "summarize_context", "context_compact":
            return .compacting
        case "web_search", "websearch", "search_web", "web_fetch", "webfetch", "fetch_url",
             "read_url", "read_url_content", "open_browser_url", "google_search",
             "browser", "browse", "open_url", "navigate", "http_request":
            return .searching
        case "read", "read_file", "view_file", "view_file_outline", "view_code_item",
             "grep", "grep_search", "ripgrep", "rg", "glob", "find", "find_by_name",
             "codebase_search", "code_search", "search_files", "file_search",
             "list_dir", "ls", "cat", "read_resource", "list_resources":
            return .reading
        case "edit", "write", "edit_file", "write_file", "write_to_file",
             "replace_file_content", "multi_replace_file_content", "apply_patch",
             "multiedit", "notebook_edit", "notebookedit", "create_file",
             "delete_file", "str_replace", "str_replace_editor", "generate_image":
            return .coding
        case "codemode", "batch", "execute_script", "run_script", "run_tests", "build", "compile":
            return .running
        case "bash", "shell", "shell_command", "shell_exec", "exec_command",
             "execute_command", "run_command", "run_shell_command", "write_stdin",
             "command_status", "send_command_input", "powershell", "cmd",
             "terminal", "manage_task":
            return .running_cmd
        case "task", "agent", "invoke_subagent", "spawn_agent", "delegate_task",
             "sequential_thinking", "todowrite", "todo_write", "plan":
            return .thinking
        default:
            break
        }

        // Ordered fallback matching so code search (grep/codebase_search) maps to `.reading`, not `.searching`,
        // and script/batch execution maps to `.running`, not `.running_cmd`.
        if leaf.contains("ask") || leaf.contains("permission") || leaf.contains("elicitation")
            || leaf.contains("approval") || leaf.contains("request_user_input")
            || leaf.contains("notify_user") || leaf.contains("exit_plan_mode") {
            return .asking
        }
        if leaf.contains("compact") || leaf.contains("compress") {
            return .compacting
        }
        if leaf.contains("grep") || leaf.contains("glob") || leaf.contains("codebase_search")
            || leaf.contains("code_search") || leaf.contains("search_files")
            || leaf.contains("read_file") || leaf.contains("view_file") || leaf.contains("list_dir")
            || leaf.contains("find_by_name") {
            return .reading
        }
        if leaf.hasPrefix("browser") || leaf.contains("web") || leaf.contains("fetch")
            || leaf.contains("browse") || leaf.contains("browser") || leaf.contains("search_web")
            || leaf.contains("url") || leaf.contains("http_request") {
            return .searching
        }
        if leaf.contains("edit") || leaf.contains("write") || leaf.contains("patch")
            || leaf.contains("replace") || leaf.contains("generate_image") {
            return .coding
        }
        if leaf.contains("codemode") || leaf.contains("execute_script") || leaf.contains("run_script") {
            return .running
        }
        if leaf.contains("bash") || leaf.contains("shell") || leaf.contains("command")
            || leaf.contains("exec") || leaf.contains("terminal") {
            return .running_cmd
        }
        if leaf.contains("subagent") || leaf.contains("delegate") || leaf.contains("think") || leaf.contains("reason") {
            return .thinking
        }
        if leaf.contains("read") || leaf.contains("view") || leaf.contains("inspect") {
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

    public func naturalFromLabel(language: StageLanguage, seed: String? = nil) -> String {
        let pool: [String]
        switch (self, language) {
        case (.handoff, .zh): pool = ["这个交给你啦", "交接给你跟进", "这边先转给你"]
        case (.handoff, .en): pool = ["Handing this over", "Passing this to you", "Over to you"]
        case (.dispatch, .zh): pool = ["派个活给你", "这项交给你跑", "帮我接一下这单"]
        case (.dispatch, .en): pool = ["Dispatching this task", "Sending this your way", "Got a task for you"]
        case (.question, .zh): pool = ["想跟你核对一下", "问个小问题", "帮我看眼这个"]
        case (.question, .en): pool = ["Quick question for you", "Mind checking this?", "Need a quick check"]
        case (.reply, .zh): pool = ["回复你啦", "给你同步一下", "这边有结论了"]
        case (.reply, .en): pool = ["Replying back", "Here's an update", "Got an answer"]
        case (.worker_done, .zh): pool = ["这边交差啦", "搞定了，汇报一下", "任务跑完啦"]
        case (.worker_done, .en): pool = ["Task wrapped up", "Reporting back, done", "Finished my part"]
        case (.collab, _): return ""
        }
        return Self.pickDeterministic(from: pool, salt: "from|\(rawValue)", seed: seed)
    }

    public func naturalToReplyLabel(language: StageLanguage, seed: String? = nil) -> String {
        let pool: [String]
        switch (self, language) {
        case (.handoff, .zh): pool = ["收到，我来接手", "交给我吧，马上看", "好，我接着跟进"]
        case (.handoff, .en): pool = ["Got it, taking over", "On it, picking this up", "Copy that, diving in"]
        case (.dispatch, .zh): pool = ["好，这就开工", "收到派活，开始处理", "明白，立刻动手"]
        case (.dispatch, .en): pool = ["On it right away", "Got the task, starting now", "Copy, getting to work"]
        case (.question, .zh): pool = ["我来查一下", "稍等，我看看", "收到，这就核对"]
        case (.question, .en): pool = ["Let me check", "Looking into it", "Checking right now"]
        case (.reply, .zh): pool = ["收到回复，明白", "好，清楚了", "收到，继续推进"]
        case (.reply, .en): pool = ["Got it, makes sense", "Thanks, continuing", "Copy, moving ahead"]
        case (.worker_done, .zh): pool = ["收到结果，辛苦啦", "好，我来收口", "收到，验收一下"]
        case (.worker_done, .en): pool = ["Got the results, thanks", "Nice, wrapping up", "Received, reviewing now"]
        case (.collab, _): return ""
        }
        return Self.pickDeterministic(from: pool, salt: "to|\(rawValue)", seed: seed)
    }

    private static func pickDeterministic(from pool: [String], salt: String, seed: String?) -> String {
        guard !pool.isEmpty else { return "" }
        guard let seed, !seed.isEmpty, pool.count > 1 else {
            return pool[0]
        }
        let idx = Int(StableHash.fnv1a64("\(salt)|\(seed)") % UInt64(pool.count))
        return pool[idx]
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
    public static let maxReplySummaryLength: Int = 40

    public let id: String
    public let fromBot: String
    public let toBot: String
    public let kind: BotInteractionKind
    public let summary: String
    public let replySummary: String
    public let startedAt: Double
    public let expiresAt: Double
    public let source: String

    enum CodingKeys: String, CodingKey {
        case id
        case fromBot
        case toBot
        case kind
        case summary
        case replySummary = "reply_summary"
        case startedAt
        case expiresAt
        case source
    }

    public init(
        id: String,
        fromBot: String,
        toBot: String,
        kind: BotInteractionKind,
        summary: String,
        replySummary: String = "",
        startedAt: Double,
        expiresAt: Double,
        source: String
    ) {
        self.id = id
        self.fromBot = fromBot
        self.toBot = toBot
        self.kind = kind
        self.summary = Self.sanitizeSummary(summary)
        self.replySummary = BubbleLineSanitizer.sanitize(replySummary, maxLength: Self.maxReplySummaryLength) ?? ""
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.source = source
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            fromBot: try c.decode(String.self, forKey: .fromBot),
            toBot: try c.decode(String.self, forKey: .toBot),
            kind: try c.decode(BotInteractionKind.self, forKey: .kind),
            summary: try c.decodeIfPresent(String.self, forKey: .summary) ?? "",
            replySummary: try c.decodeIfPresent(String.self, forKey: .replySummary) ?? "",
            startedAt: try c.decode(Double.self, forKey: .startedAt),
            expiresAt: try c.decode(Double.self, forKey: .expiresAt),
            source: try c.decode(String.self, forKey: .source)
        )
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
        var obj: [String: Any] = [
            "id": id,
            "from_bot": fromBot,
            "to_bot": toBot,
            "kind": kind.rawValue,
            "summary": summary,
            "started_at": startedAt,
            "expires_at": expiresAt
        ]
        if !replySummary.isEmpty {
            obj["reply_summary"] = replySummary
        }
        return obj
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

// MARK: - Movement, Gait & Animation Policy (Locomotion vs Stationary Office/Idle)

/// Deterministic horizontal locomotion gait used to separate calm short walks from longer runs.
public enum StageLocomotionGait: String, Equatable, Sendable {
    case stationary
    case walking
    case running

    public var isMoving: Bool {
        self != .stationary
    }

    public var frameDurationScale: Double {
        switch self {
        case .walking: return 1.45
        case .stationary, .running: return 1.0
        }
    }
}

/// Participant role during a cross-bot choreography sequence.
public enum InteractionRole: String, Equatable, Sendable {
    case sender
    case receiver
}

/// Normalized choreography phase across a cross-bot interaction lifecycle (v1.1 contract §1.3).
public enum InteractionChoreographyPhase: String, Equatable, Sendable {
    case approach
    case send
    case inFlight
    case receive
    case settle

    public static func from(progress rawProgress: Double) -> InteractionChoreographyPhase {
        let p = min(max(rawProgress.isFinite ? rawProgress : 0.0, 0.0), 1.0)
        if p < 0.15 { return .approach }
        if p < 0.38 { return .send }
        if p < 0.68 { return .inFlight }
        if p < 0.90 { return .receive }
        return .settle
    }

    public static func isTokenInFlight(progress rawProgress: Double) -> Bool {
        let p = min(max(rawProgress.isFinite ? rawProgress : 0.0, 0.0), 1.0)
        return p >= 0.38 && p < 0.68
    }
}

/// Role- and phase-aware pose cue for cross-bot interactions with graceful legacy pack fallback metadata.
public struct StageInteractionChoreographyCue: Equatable, Sendable {
    public let role: InteractionRole
    public let phase: InteractionChoreographyPhase
    public let kind: BotInteractionKind
    public let baseAnimation: PetAnimationName
    public let preferredExtendedKey: String?
    public let fallbackBaseAnimation: PetAnimationName
    public let fallbackExtendedKey: String?
    public let progress: Double
    public let tokenInFlight: Bool

    public init(
        role: InteractionRole,
        phase: InteractionChoreographyPhase,
        kind: BotInteractionKind,
        baseAnimation: PetAnimationName,
        preferredExtendedKey: String?,
        fallbackBaseAnimation: PetAnimationName,
        fallbackExtendedKey: String?,
        progress: Double,
        tokenInFlight: Bool
    ) {
        self.role = role
        self.phase = phase
        self.kind = kind
        self.baseAnimation = baseAnimation
        self.preferredExtendedKey = preferredExtendedKey
        self.fallbackBaseAnimation = fallbackBaseAnimation
        self.fallbackExtendedKey = fallbackExtendedKey
        self.progress = progress
        self.tokenInFlight = tokenInFlight
    }

    public static func resolve(
        kind: BotInteractionKind,
        role: InteractionRole,
        progress rawProgress: Double
    ) -> StageInteractionChoreographyCue {
        let p = min(max(rawProgress.isFinite ? rawProgress : 0.0, 0.0), 1.0)
        let phase = InteractionChoreographyPhase.from(progress: p)
        let tokenInFlight = InteractionChoreographyPhase.isTokenInFlight(progress: p)

        let baseAnimation: PetAnimationName
        let preferredExtendedKey: String?
        let fallbackBase: PetAnimationName
        let fallbackExtended: String?

        if kind == .collab {
            baseAnimation = .waving
            preferredExtendedKey = "collab"
            fallbackBase = .waving
            fallbackExtended = "handoff"
        } else if role == .receiver {
            // v1.1 two-stage receiver choreography:
            // Stage 1 (approach / send / inFlight): ready wave preparing to catch the packet.
            // Stage 2 (receive / settle, p >= 0.68): reply acknowledgement row 29 with legacy waving fallback.
            baseAnimation = .waving
            preferredExtendedKey = (phase == .receive || phase == .settle) ? "reply" : nil
            fallbackBase = .waving
            fallbackExtended = nil
        } else {
            // Sender: emit kind-specific throw pose through inFlight, then settle back to calm idle gaze.
            let senderFinished = (phase == .receive || phase == .settle)
            if senderFinished {
                baseAnimation = .idle
                preferredExtendedKey = nil
                fallbackBase = .idle
                fallbackExtended = nil
            } else {
                switch kind {
                case .handoff:
                    baseAnimation = .idle
                    preferredExtendedKey = "handoff"
                    fallbackBase = .waving
                    fallbackExtended = nil
                case .dispatch:
                    baseAnimation = .idle
                    preferredExtendedKey = "dispatch"
                    fallbackBase = .waving
                    fallbackExtended = nil
                case .worker_done:
                    baseAnimation = .idle
                    preferredExtendedKey = "worker_done"
                    fallbackBase = .review
                    fallbackExtended = nil
                case .question:
                    baseAnimation = .waiting
                    preferredExtendedKey = "question"
                    fallbackBase = .waiting
                    fallbackExtended = nil
                case .reply:
                    baseAnimation = .waving
                    preferredExtendedKey = "reply"
                    fallbackBase = .waving
                    fallbackExtended = nil
                case .collab:
                    baseAnimation = .waving
                    preferredExtendedKey = "collab"
                    fallbackBase = .waving
                    fallbackExtended = "handoff"
                }
            }
        }

        return StageInteractionChoreographyCue(
            role: role,
            phase: phase,
            kind: kind,
            baseAnimation: baseAnimation,
            preferredExtendedKey: preferredExtendedKey,
            fallbackBaseAnimation: fallbackBase,
            fallbackExtendedKey: fallbackExtended,
            progress: p,
            tokenInFlight: tokenInFlight
        )
    }
}

// MARK: - 16-bit Stage Pixel Particle Kinds (Contract §1.4)

/// Discrete 16-bit pixel particle effects emitted per stage state and choreography phase.
/// Covers every named particle in v1.1 spec §1.4 (19 explicit cases: 16 base/state + 3 collab phases).
public enum StageParticleKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case walkDust = "walk_dust"
    case dashDust = "dash"
    case thought = "thought"
    case reading = "reading"
    case coding = "code"
    case busy = "busy"
    case terminal = "cmd"
    case scan = "scan"
    case compact = "compact"
    case doze = "doze"
    case zzz = "zzz"
    case done = "done"
    case proud = "proud"
    case asking = "alert"
    case waiting = "waiting"
    case error = "error"
    case collabSend = "collab_send"
    case collabReady = "collab_ready"
    case collabRecv = "collab_recv"
}

/// Pure deterministic secondary micro-motion profile (bob, breath squash/stretch, tilt, spark/particle tag).
/// Always returns zeroed neutral values when `reduceMotion == true`.
public struct StageSecondaryMotionProfile: Equatable, Sendable {
    public let bobY: Double
    public let breathScaleX: Double
    public let breathScaleY: Double
    public let tiltRad: Double
    public let sparkKind: String?
    public let particleKind: StageParticleKind?
    public let isDozing: Bool
    public let isSleeping: Bool

    public static let neutral = StageSecondaryMotionProfile(
        bobY: 0.0,
        breathScaleX: 1.0,
        breathScaleY: 1.0,
        tiltRad: 0.0,
        sparkKind: nil,
        particleKind: nil,
        isDozing: false,
        isSleeping: false
    )

    public init(
        bobY: Double,
        breathScaleX: Double,
        breathScaleY: Double,
        tiltRad: Double,
        sparkKind: String?,
        particleKind: StageParticleKind? = nil,
        isDozing: Bool,
        isSleeping: Bool = false
    ) {
        self.bobY = bobY
        self.breathScaleX = breathScaleX
        self.breathScaleY = breathScaleY
        self.tiltRad = tiltRad
        self.particleKind = particleKind ?? sparkKind.flatMap { StageParticleKind(rawValue: $0) }
        self.sparkKind = sparkKind ?? self.particleKind?.rawValue
        self.isDozing = isDozing
        self.isSleeping = isSleeping
    }

    public static func resolve(
        phase: BotStagePhase,
        activity: BotActivityKind?,
        gait: StageLocomotionGait,
        idleDurationSec: Double,
        interactionRole: InteractionRole?,
        interactionPhase: InteractionChoreographyPhase?,
        reduceMotion: Bool,
        now: Double,
        isWaitingOnly: Bool = false
    ) -> StageSecondaryMotionProfile {
        if reduceMotion {
            return .neutral
        }
        let t = now.isFinite ? now : 0.0

        switch gait {
        case .running:
            return StageSecondaryMotionProfile(
                bobY: abs(sin(t * 14.0)) * 3.0,
                breathScaleX: 1.02,
                breathScaleY: 0.98,
                tiltRad: 0.06,
                sparkKind: StageParticleKind.dashDust.rawValue,
                particleKind: .dashDust,
                isDozing: false,
                isSleeping: false
            )
        case .walking:
            return StageSecondaryMotionProfile(
                bobY: abs(sin(t * 8.0)) * 0.8,
                breathScaleX: 1.0,
                breathScaleY: 1.0,
                tiltRad: 0.0,
                sparkKind: StageParticleKind.walkDust.rawValue,
                particleKind: .walkDust,
                isDozing: false,
                isSleeping: false
            )
        case .stationary:
            break
        }

        if let ixPhase = interactionPhase, let role = interactionRole {
            switch ixPhase {
            case .send:
                let sign = (role == .sender) ? 1.0 : -1.0
                let particle: StageParticleKind = (role == .sender) ? .collabSend : .collabReady
                return StageSecondaryMotionProfile(
                    bobY: (role == .sender ? 2.2 : abs(sin(t * 7.0)) * 1.8),
                    breathScaleX: 1.0 + (role == .sender ? 0.02 : 0.0),
                    breathScaleY: 1.0 - (role == .sender ? 0.02 : 0.0),
                    tiltRad: 0.05 * sign,
                    sparkKind: particle.rawValue,
                    particleKind: particle,
                    isDozing: false,
                    isSleeping: false
                )
            case .receive:
                let sign = (role == .receiver) ? 1.0 : -1.0
                let particle: StageParticleKind? = (role == .receiver) ? .collabRecv : nil
                return StageSecondaryMotionProfile(
                    bobY: (role == .receiver ? 1.8 : 0.4),
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + (role == .receiver ? 0.02 : 0.0),
                    tiltRad: 0.035 * sign,
                    sparkKind: particle?.rawValue,
                    particleKind: particle,
                    isDozing: false,
                    isSleeping: false
                )
            case .approach:
                let particle: StageParticleKind? = (role == .receiver) ? .collabReady : nil
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 4.5)) * 0.8,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + sin(t * 4.0) * 0.012,
                    tiltRad: (role == .sender ? 0.02 : -0.02),
                    sparkKind: particle?.rawValue,
                    particleKind: particle,
                    isDozing: false,
                    isSleeping: false
                )
            case .inFlight:
                let particle: StageParticleKind = (role == .receiver) ? .collabReady : .collabSend
                return StageSecondaryMotionProfile(
                    bobY: (role == .receiver ? abs(sin(t * 7.0)) * 1.8 : abs(sin(t * 4.5)) * 0.6),
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + sin(t * 4.0) * 0.012,
                    tiltRad: (role == .sender ? 0.02 : -0.02),
                    sparkKind: particle.rawValue,
                    particleKind: particle,
                    isDozing: false,
                    isSleeping: false
                )
            case .settle:
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 4.5)) * 0.5,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + sin(t * 4.0) * 0.01,
                    tiltRad: 0.0,
                    sparkKind: nil,
                    particleKind: nil,
                    isDozing: false,
                    isSleeping: false
                )
            }
        }

        switch phase {
        case .working, .entering(next: .working):
            switch activity {
            case .coding:
                let w = sin(t * 7.5)
                return StageSecondaryMotionProfile(
                    bobY: w * 0.6,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + w * 0.015,
                    tiltRad: 0.015,
                    sparkKind: StageParticleKind.coding.rawValue,
                    particleKind: .coding,
                    isDozing: false
                )
            case .running_cmd:
                let w = sin(t * 9.0)
                return StageSecondaryMotionProfile(
                    bobY: abs(w) * 0.9,
                    breathScaleX: 1.015,
                    breathScaleY: 0.985,
                    tiltRad: w * 0.02,
                    sparkKind: StageParticleKind.terminal.rawValue,
                    particleKind: .terminal,
                    isDozing: false
                )
            case .running:
                let w = sin(t * 8.0)
                return StageSecondaryMotionProfile(
                    bobY: abs(w) * 0.8,
                    breathScaleX: 1.012,
                    breathScaleY: 0.988,
                    tiltRad: w * 0.018,
                    sparkKind: StageParticleKind.busy.rawValue,
                    particleKind: .busy,
                    isDozing: false
                )
            case .thinking:
                return StageSecondaryMotionProfile(
                    bobY: sin(t * 2.2) * 0.5,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + sin(t * 2.2) * 0.012,
                    tiltRad: sin(t * 2.2) * 0.03,
                    sparkKind: StageParticleKind.thought.rawValue,
                    particleKind: .thought,
                    isDozing: false
                )
            case .searching:
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 3.5)) * 0.7,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0,
                    tiltRad: sin(t * 3.5) * 0.035,
                    sparkKind: StageParticleKind.scan.rawValue,
                    particleKind: .scan,
                    isDozing: false
                )
            case .compacting:
                let w = sin(t * 5.0)
                return StageSecondaryMotionProfile(
                    bobY: 0.0,
                    breathScaleX: 1.0 + w * 0.025,
                    breathScaleY: 1.0 - w * 0.025,
                    tiltRad: 0.0,
                    sparkKind: StageParticleKind.compact.rawValue,
                    particleKind: .compact,
                    isDozing: false
                )
            case .reading:
                let w = sin(t * 2.4)
                return StageSecondaryMotionProfile(
                    bobY: 0.0,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + w * 0.015,
                    tiltRad: 0.01,
                    sparkKind: StageParticleKind.reading.rawValue,
                    particleKind: .reading,
                    isDozing: false
                )
            case .asking:
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 5.0)) * 1.6,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + abs(sin(t * 5.0)) * 0.02,
                    tiltRad: 0.0,
                    sparkKind: StageParticleKind.asking.rawValue,
                    particleKind: .asking,
                    isDozing: false
                )
            case .proud:
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 6.0)) * 2.8,
                    breathScaleX: 1.02,
                    breathScaleY: 1.02,
                    tiltRad: sin(t * 6.0) * 0.03,
                    sparkKind: StageParticleKind.proud.rawValue,
                    particleKind: .proud,
                    isDozing: false
                )
            case nil:
                let w = sin(t * 3.2)
                return StageSecondaryMotionProfile(
                    bobY: 0.0,
                    breathScaleX: 1.0 - w * 0.012,
                    breathScaleY: 1.0 + w * 0.018,
                    tiltRad: 0.0,
                    sparkKind: nil,
                    particleKind: nil,
                    isDozing: false
                )
            }
        case .waiting, .entering(next: .waiting):
            if isWaitingOnly {
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 2.6)) * 0.7,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + sin(t * 2.4) * 0.012,
                    tiltRad: 0.0,
                    sparkKind: StageParticleKind.waiting.rawValue,
                    particleKind: .waiting,
                    isDozing: false
                )
            }
            return StageSecondaryMotionProfile(
                bobY: abs(sin(t * 5.0)) * 1.6,
                breathScaleX: 1.0,
                breathScaleY: 1.0 + abs(sin(t * 5.0)) * 0.02,
                tiltRad: sin(t * 2.5) * 0.02,
                sparkKind: StageParticleKind.asking.rawValue,
                particleKind: .asking,
                isDozing: false
            )
        case .failed, .entering(next: .failed):
            return StageSecondaryMotionProfile(
                bobY: 0.0,
                breathScaleX: 1.02,
                breathScaleY: 0.97,
                tiltRad: sin(t * 18.0) * 0.04,
                sparkKind: StageParticleKind.error.rawValue,
                particleKind: .error,
                isDozing: false
            )
        case .reviewing, .entering(next: .reviewing):
            let amp = (activity == .proud) ? 2.8 : 1.5
            let particle: StageParticleKind = (activity == .proud) ? .proud : .done
            return StageSecondaryMotionProfile(
                bobY: abs(sin(t * 6.0)) * amp,
                breathScaleX: 1.01,
                breathScaleY: 1.015,
                tiltRad: sin(t * 4.0) * 0.025,
                sparkKind: particle.rawValue,
                particleKind: particle,
                isDozing: false
            )
        case .duty, .roaming, .entering(next: .duty), .entering(next: .roaming):
            if idleDurationSec >= 120.0 {
                let w = sin(t * 1.1)
                return StageSecondaryMotionProfile(
                    bobY: 0.0,
                    breathScaleX: 1.0 - w * 0.02,
                    breathScaleY: 1.0 + w * 0.03,
                    tiltRad: 0.04,
                    sparkKind: StageParticleKind.zzz.rawValue,
                    particleKind: .zzz,
                    isDozing: false,
                    isSleeping: true
                )
            }
            if idleDurationSec >= 45.0 {
                let w = sin(t * 1.6)
                return StageSecondaryMotionProfile(
                    bobY: 0.0,
                    breathScaleX: 1.0 - w * 0.015,
                    breathScaleY: 1.0 + w * 0.022,
                    tiltRad: 0.025,
                    sparkKind: StageParticleKind.doze.rawValue,
                    particleKind: .doze,
                    isDozing: true,
                    isSleeping: false
                )
            }
            let w = sin(t * 2.0)
            return StageSecondaryMotionProfile(
                bobY: 0.0,
                breathScaleX: 1.0 - w * 0.008,
                breathScaleY: 1.0 + w * 0.012,
                tiltRad: 0.0,
                sparkKind: nil,
                particleKind: nil,
                isDozing: false,
                isSleeping: false
            )
        case .leaving:
            return .neutral
        }
    }
}

/// Distinguishes actual horizontal displacement from stationary desk/idle poses.
public enum StageMovementState: String, Equatable, Sendable {
    case stationary
    case movingLeft
    case movingRight

    public var isMoving: Bool {
        self != .stationary
    }

    public var locomotionAnimation: PetAnimationName? {
        switch self {
        case .stationary: return nil
        case .movingLeft: return .runningLeft
        case .movingRight: return .runningRight
        }
    }

    public static func from(deltaX: Double, epsilon: Double = StageAnimationPolicy.movementEpsilonPt) -> StageMovementState {
        guard deltaX.isFinite, abs(deltaX) > max(0.0, epsilon) else {
            return .stationary
        }
        return deltaX > 0.0 ? .movingRight : .movingLeft
    }
}

/// Pure deterministic animation resolver separating horizontal locomotion from stationary poses.
/// Supports v0.6 walking/running gaits, `running_cmd` Row 7 mapping, calm doze/sleep poses,
/// short transition keys, and dual-role cross-bot interaction choreography with graceful legacy fallback.
public enum StageAnimationPolicy {
    public static let movementEpsilonPt: Double = 0.25

    public struct AnimationSelection: Equatable, Sendable {
        public let baseAnimation: PetAnimationName
        public let preferredExtendedKey: String?
        public let movement: StageMovementState
        public let gait: StageLocomotionGait
        public let frameDurationScale: Double

        public init(
            baseAnimation: PetAnimationName,
            preferredExtendedKey: String?,
            movement: StageMovementState,
            gait: StageLocomotionGait = .stationary,
            frameDurationScale: Double = 1.0
        ) {
            self.baseAnimation = baseAnimation
            self.preferredExtendedKey = preferredExtendedKey
            self.movement = movement
            self.gait = gait
            self.frameDurationScale = frameDurationScale
        }
    }

    public static func resolve(
        phase: BotStagePhase,
        activity: BotActivityKind?,
        deltaX: Double,
        isDragging: Bool = false,
        inClickReaction: Bool = false,
        clickElapsed: Double = 0.0,
        clickHopDurationSec: Double = 0.42,
        inDutyWave: Bool = false,
        activeInteractionKind: BotInteractionKind? = nil,
        interactionRole: InteractionRole? = nil,
        interactionPhase: InteractionChoreographyPhase? = nil,
        gait: StageLocomotionGait = .running,
        isDozing: Bool = false,
        isSleeping: Bool = false,
        transitionExtendedKey: String? = nil,
        epsilon: Double = movementEpsilonPt
    ) -> AnimationSelection {
        if isDragging {
            return AnimationSelection(baseAnimation: .jumping, preferredExtendedKey: nil, movement: .stationary)
        }
        if inClickReaction {
            let anim: PetAnimationName = clickElapsed < clickHopDurationSec ? .jumping : .waving
            return AnimationSelection(baseAnimation: anim, preferredExtendedKey: nil, movement: .stationary)
        }

        let movement = StageMovementState.from(deltaX: deltaX, epsilon: epsilon)
        if let locomotion = movement.locomotionAnimation {
            let resolvedGait: StageLocomotionGait = (gait == .walking) ? .walking : .running
            let walkExtKey: String? = {
                guard resolvedGait == .walking else { return nil }
                return movement == .movingRight ? "walking-right" : "walking-left"
            }()
            return AnimationSelection(
                baseAnimation: locomotion,
                preferredExtendedKey: walkExtKey,
                movement: movement,
                gait: resolvedGait,
                frameDurationScale: resolvedGait.frameDurationScale
            )
        }

        if let ixKind = activeInteractionKind,
           phase != .leaving,
           phase != .failed,
           phase != .entering(next: .failed),
           activity != .asking,
           phase != .waiting,
           phase != .entering(next: .waiting) {
            let role = interactionRole ?? .sender
            let progress: Double = {
                switch interactionPhase {
                case .approach: return 0.10
                case .send: return 0.30
                case .inFlight: return 0.55
                case .receive: return 0.78
                case .settle: return 0.95
                case nil: return 0.30
                }
            }()
            let cue = StageInteractionChoreographyCue.resolve(kind: ixKind, role: role, progress: progress)
            return AnimationSelection(
                baseAnimation: cue.baseAnimation,
                preferredExtendedKey: cue.preferredExtendedKey,
                movement: .stationary
            )
        }

        if let txKey = transitionExtendedKey, !txKey.isEmpty, phase != .leaving, activity != .asking {
            let base: PetAnimationName = {
                switch phase {
                case .waiting, .entering(next: .waiting): return .waiting
                case .failed, .entering(next: .failed): return .failed
                case .reviewing, .entering(next: .reviewing): return .review
                default: return .idle
                }
            }()
            return AnimationSelection(
                baseAnimation: base,
                preferredExtendedKey: txKey,
                movement: .stationary
            )
        }

        switch phase {
        case .entering(let next):
            return resolveStationary(steady: next, activity: activity, inDutyWave: inDutyWave, isDozing: isDozing, isSleeping: isSleeping)
        case .working:
            return resolveStationary(steady: .working, activity: activity, inDutyWave: inDutyWave, isDozing: isDozing, isSleeping: isSleeping)
        case .waiting:
            return resolveStationary(steady: .waiting, activity: activity, inDutyWave: inDutyWave, isDozing: isDozing, isSleeping: isSleeping)
        case .failed:
            return resolveStationary(steady: .failed, activity: activity, inDutyWave: inDutyWave, isDozing: isDozing, isSleeping: isSleeping)
        case .reviewing:
            return resolveStationary(steady: .reviewing, activity: activity, inDutyWave: inDutyWave, isDozing: isDozing, isSleeping: isSleeping)
        case .duty:
            return resolveStationary(steady: .duty, activity: activity, inDutyWave: inDutyWave, isDozing: isDozing, isSleeping: isSleeping)
        case .roaming:
            return resolveStationary(steady: .roaming, activity: activity, inDutyWave: inDutyWave, isDozing: isDozing, isSleeping: isSleeping)
        case .leaving:
            return AnimationSelection(baseAnimation: .idle, preferredExtendedKey: nil, movement: .stationary)
        }
    }

    private static func resolveStationary(
        steady: SteadyPhase,
        activity: BotActivityKind?,
        inDutyWave: Bool,
        isDozing: Bool = false,
        isSleeping: Bool = false
    ) -> AnimationSelection {
        switch steady {
        case .working:
            if activity == .asking {
                return AnimationSelection(baseAnimation: .waiting, preferredExtendedKey: "asking", movement: .stationary)
            }
            if activity == .proud {
                return AnimationSelection(baseAnimation: .review, preferredExtendedKey: "proud", movement: .stationary)
            }
            if activity == .running {
                return AnimationSelection(baseAnimation: .running, preferredExtendedKey: nil, movement: .stationary)
            }
            if activity == .running_cmd {
                return AnimationSelection(baseAnimation: .running, preferredExtendedKey: "running_cmd", movement: .stationary)
            }
            return AnimationSelection(
                baseAnimation: .idle,
                preferredExtendedKey: activity?.rawValue,
                movement: .stationary
            )
        case .waiting:
            let extKey = (activity == .asking) ? "asking" : nil
            return AnimationSelection(baseAnimation: .waiting, preferredExtendedKey: extKey, movement: .stationary)
        case .failed:
            return AnimationSelection(baseAnimation: .failed, preferredExtendedKey: nil, movement: .stationary)
        case .reviewing:
            let extKey = (activity == .proud) ? "proud" : activity?.rawValue
            return AnimationSelection(baseAnimation: .review, preferredExtendedKey: extKey, movement: .stationary)
        case .duty, .roaming:
            if inDutyWave {
                return AnimationSelection(baseAnimation: .waving, preferredExtendedKey: nil, movement: .stationary)
            }
            if isSleeping {
                return AnimationSelection(baseAnimation: .idle, preferredExtendedKey: "sleeping", movement: .stationary)
            }
            if isDozing {
                return AnimationSelection(baseAnimation: .idle, preferredExtendedKey: "dozing", movement: .stationary)
            }
            return AnimationSelection(baseAnimation: .idle, preferredExtendedKey: nil, movement: .stationary)
        }
    }
}

// MARK: - Snapshot Projection Report

/// Summary returned by `StageStateMachine.applySnapshot(...)` and `wake(...)` for controller wiring and tests.
public struct StageProjectionReport: Equatable, Sendable {
    public let visible: Bool
    public let visibilityReason: String
    public let visibleEntityIds: [String]
    public let activeEntityIds: [String]
    public let suppressedNestedEntityIds: [String]
    public let unrecognizedHostHints: [String: String]
    public let enteredEntityIds: [String]
    public let updatedEntityIds: [String]
    public let exitedEntityIds: [String]
    public let soundAlerts: [SoundAlertEvent]

    public init(
        visible: Bool,
        visibilityReason: String,
        visibleEntityIds: [String],
        activeEntityIds: [String],
        suppressedNestedEntityIds: [String],
        unrecognizedHostHints: [String: String],
        enteredEntityIds: [String],
        updatedEntityIds: [String],
        exitedEntityIds: [String],
        soundAlerts: [SoundAlertEvent]
    ) {
        self.visible = visible
        self.visibilityReason = visibilityReason
        self.visibleEntityIds = visibleEntityIds
        self.activeEntityIds = activeEntityIds
        self.suppressedNestedEntityIds = suppressedNestedEntityIds
        self.unrecognizedHostHints = unrecognizedHostHints
        self.enteredEntityIds = enteredEntityIds
        self.updatedEntityIds = updatedEntityIds
        self.exitedEntityIds = exitedEntityIds
        self.soundAlerts = soundAlerts
    }
}

/// Summary returned by `StageStateMachine.recallAllPets(now:)`.
/// Slice 13 must persist the restored config/state and update `SnapshotContext` with these cleared flags.
public struct StageRecallResult: Equatable, Sendable {
    public let restoredEnabled: Bool
    public let cancelledPause: Bool
    public let unhiddenEntityIds: [String]
    public let clearedAnchorCount: Int
    public let clearedPeekCount: Int
    public let showcasedEntityIds: [String]
    public let showedOnboardingGuide: Bool
    public let visible: Bool
    public let visibilityReason: String
    public let showcaseUntil: Double?

    public init(
        restoredEnabled: Bool,
        cancelledPause: Bool,
        unhiddenEntityIds: [String],
        clearedAnchorCount: Int,
        clearedPeekCount: Int,
        showcasedEntityIds: [String],
        showedOnboardingGuide: Bool,
        visible: Bool,
        visibilityReason: String,
        showcaseUntil: Double?
    ) {
        self.restoredEnabled = restoredEnabled
        self.cancelledPause = cancelledPause
        self.unhiddenEntityIds = unhiddenEntityIds
        self.clearedAnchorCount = clearedAnchorCount
        self.clearedPeekCount = clearedPeekCount
        self.showcasedEntityIds = showcasedEntityIds
        self.showedOnboardingGuide = showedOnboardingGuide
        self.visible = visible
        self.visibilityReason = visibilityReason
        self.showcaseUntil = showcaseUntil
    }
}

/// Visibility policy for the top-right 14×14 pixel activity badge.
/// Preserves the badge even when a `v04`/`v05` pack plays its extended sprite animation so activity semantics stay clear.
public enum ActivityBadgePolicy {
    public static func shouldShowBadge(activity: BotActivityKind?, usedExtended: Bool) -> Bool {
        _ = usedExtended
        return activity != nil
    }
}
