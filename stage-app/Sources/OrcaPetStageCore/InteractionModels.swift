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

/// Normalized choreography phase across a cross-bot interaction lifecycle.
public enum InteractionChoreographyPhase: String, Equatable, Sendable {
    case approach
    case send
    case inFlight
    case receive
    case settle

    public static func from(progress rawProgress: Double) -> InteractionChoreographyPhase {
        let p = min(max(rawProgress.isFinite ? rawProgress : 0.0, 0.0), 1.0)
        if p < 0.18 { return .approach }
        if p < 0.45 { return .send }
        if p < 0.68 { return .inFlight }
        if p < 0.90 { return .receive }
        return .settle
    }

    public static func isTokenInFlight(progress rawProgress: Double) -> Bool {
        let p = min(max(rawProgress.isFinite ? rawProgress : 0.0, 0.0), 1.0)
        return p >= 0.22 && p < 0.72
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
        let preferredExtendedKey: String
        let fallbackBase: PetAnimationName
        let fallbackExtended: String?

        switch kind {
        case .handoff:
            baseAnimation = .idle
            preferredExtendedKey = "handoff"
            fallbackBase = (role == .sender) ? .waving : .waiting
            fallbackExtended = nil
        case .dispatch:
            baseAnimation = .idle
            preferredExtendedKey = "dispatch"
            fallbackBase = (role == .sender) ? .waving : .waiting
            fallbackExtended = nil
        case .worker_done:
            baseAnimation = .idle
            preferredExtendedKey = "worker_done"
            fallbackBase = (role == .sender) ? .review : .waving
            fallbackExtended = nil
        case .question:
            baseAnimation = .waiting
            preferredExtendedKey = "question"
            fallbackBase = .waiting
            fallbackExtended = nil
        case .reply:
            baseAnimation = .waving
            preferredExtendedKey = "reply"
            fallbackBase = (role == .sender) ? .waving : .idle
            fallbackExtended = nil
        case .collab:
            baseAnimation = .waving
            preferredExtendedKey = "collab"
            fallbackBase = .waving
            fallbackExtended = "handoff"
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

/// Pure deterministic secondary micro-motion profile (bob, breath squash/stretch, tilt, spark tag).
/// Always returns zeroed neutral values when `reduceMotion == true`.
public struct StageSecondaryMotionProfile: Equatable, Sendable {
    public let bobY: Double
    public let breathScaleX: Double
    public let breathScaleY: Double
    public let tiltRad: Double
    public let sparkKind: String?
    public let isDozing: Bool
    public let isSleeping: Bool

    public static let neutral = StageSecondaryMotionProfile(
        bobY: 0.0,
        breathScaleX: 1.0,
        breathScaleY: 1.0,
        tiltRad: 0.0,
        sparkKind: nil,
        isDozing: false,
        isSleeping: false
    )

    public init(
        bobY: Double,
        breathScaleX: Double,
        breathScaleY: Double,
        tiltRad: Double,
        sparkKind: String?,
        isDozing: Bool,
        isSleeping: Bool = false
    ) {
        self.bobY = bobY
        self.breathScaleX = breathScaleX
        self.breathScaleY = breathScaleY
        self.tiltRad = tiltRad
        self.sparkKind = sparkKind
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
        now: Double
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
                sparkKind: "dash",
                isDozing: false,
                isSleeping: false
            )
        case .walking:
            return StageSecondaryMotionProfile(
                bobY: abs(sin(t * 8.0)) * 0.8,
                breathScaleX: 1.0,
                breathScaleY: 1.0,
                tiltRad: 0.0,
                sparkKind: nil,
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
                return StageSecondaryMotionProfile(
                    bobY: (role == .sender ? 2.2 : 0.6),
                    breathScaleX: 1.0 + (role == .sender ? 0.02 : 0.0),
                    breathScaleY: 1.0 - (role == .sender ? 0.02 : 0.0),
                    tiltRad: 0.05 * sign,
                    sparkKind: role == .sender ? "collab_send" : nil,
                    isDozing: false,
                    isSleeping: false
                )
            case .receive:
                let sign = (role == .receiver) ? 1.0 : -1.0
                return StageSecondaryMotionProfile(
                    bobY: (role == .receiver ? 1.8 : 0.4),
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + (role == .receiver ? 0.02 : 0.0),
                    tiltRad: 0.035 * sign,
                    sparkKind: role == .receiver ? "collab_recv" : nil,
                    isDozing: false,
                    isSleeping: false
                )
            case .approach, .inFlight, .settle:
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 4.5)) * 0.8,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + sin(t * 4.0) * 0.012,
                    tiltRad: (role == .sender ? 0.02 : -0.02),
                    sparkKind: ixPhase == .inFlight ? "collab" : nil,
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
                    sparkKind: "code",
                    isDozing: false
                )
            case .running_cmd:
                let w = sin(t * 9.0)
                return StageSecondaryMotionProfile(
                    bobY: abs(w) * 0.9,
                    breathScaleX: 1.015,
                    breathScaleY: 0.985,
                    tiltRad: w * 0.02,
                    sparkKind: "cmd",
                    isDozing: false
                )
            case .thinking:
                return StageSecondaryMotionProfile(
                    bobY: sin(t * 2.2) * 0.5,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + sin(t * 2.2) * 0.012,
                    tiltRad: sin(t * 2.2) * 0.03,
                    sparkKind: "thought",
                    isDozing: false
                )
            case .searching:
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 3.5)) * 0.7,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0,
                    tiltRad: sin(t * 3.5) * 0.035,
                    sparkKind: "scan",
                    isDozing: false
                )
            case .compacting:
                let w = sin(t * 5.0)
                return StageSecondaryMotionProfile(
                    bobY: 0.0,
                    breathScaleX: 1.0 + w * 0.025,
                    breathScaleY: 1.0 - w * 0.025,
                    tiltRad: 0.0,
                    sparkKind: "compact",
                    isDozing: false
                )
            case .reading:
                let w = sin(t * 2.4)
                return StageSecondaryMotionProfile(
                    bobY: 0.0,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + w * 0.015,
                    tiltRad: 0.01,
                    sparkKind: nil,
                    isDozing: false
                )
            case .asking:
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 5.0)) * 1.6,
                    breathScaleX: 1.0,
                    breathScaleY: 1.0 + abs(sin(t * 5.0)) * 0.02,
                    tiltRad: 0.0,
                    sparkKind: "alert",
                    isDozing: false
                )
            case .proud:
                return StageSecondaryMotionProfile(
                    bobY: abs(sin(t * 6.0)) * 2.8,
                    breathScaleX: 1.02,
                    breathScaleY: 1.02,
                    tiltRad: sin(t * 6.0) * 0.03,
                    sparkKind: "proud",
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
                    isDozing: false
                )
            }
        case .waiting, .entering(next: .waiting):
            return StageSecondaryMotionProfile(
                bobY: abs(sin(t * 5.0)) * 1.6,
                breathScaleX: 1.0,
                breathScaleY: 1.0 + abs(sin(t * 5.0)) * 0.02,
                tiltRad: sin(t * 2.5) * 0.02,
                sparkKind: "alert",
                isDozing: false
            )
        case .failed, .entering(next: .failed):
            return StageSecondaryMotionProfile(
                bobY: 0.0,
                breathScaleX: 1.02,
                breathScaleY: 0.97,
                tiltRad: sin(t * 18.0) * 0.04,
                sparkKind: "error",
                isDozing: false
            )
        case .reviewing, .entering(next: .reviewing):
            let amp = (activity == .proud) ? 2.8 : 1.5
            return StageSecondaryMotionProfile(
                bobY: abs(sin(t * 6.0)) * amp,
                breathScaleX: 1.01,
                breathScaleY: 1.015,
                tiltRad: sin(t * 4.0) * 0.025,
                sparkKind: activity == .proud ? "proud" : "done",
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
                    sparkKind: "zzz",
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
                    sparkKind: "doze",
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
            if activity == .running_cmd {
                return AnimationSelection(baseAnimation: .running, preferredExtendedKey: "running_cmd", movement: .stationary)
            }
            return AnimationSelection(
                baseAnimation: .idle,
                preferredExtendedKey: activity?.rawValue,
                movement: .stationary
            )
        case .waiting:
            let extKey = (activity == .asking) ? "asking" : activity?.rawValue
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
