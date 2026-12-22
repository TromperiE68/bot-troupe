import Foundation

// MARK: - `StageHelper say` (Agent Persona Bubble) + Built-in MCP `stage_say`

/// Parsed arguments for `StageHelper say --text '<persona line>'`.
public struct AgentSayArgs: Equatable, Sendable, CustomStringConvertible {
    public let text: String
    public let bot: String?
    public let sessionId: String?
    public let turnId: String?
    public let tool: String?
    public let connectionId: String?
    public let bestEffort: Bool
    public let transport: HookTransportPolicy

    public init(
        text: String,
        bot: String? = nil,
        sessionId: String? = nil,
        turnId: String? = nil,
        tool: String? = nil,
        connectionId: String? = nil,
        bestEffort: Bool = false,
        transport: HookTransportPolicy = HookTransportPolicy()
    ) {
        self.text = text
        self.bot = bot
        self.sessionId = sessionId
        self.turnId = turnId
        self.tool = tool
        self.connectionId = connectionId
        self.bestEffort = bestEffort
        self.transport = transport
    }

    public var description: String {
        "AgentSayArgs(bot: \(bot ?? "nil"), hasSession: \(sessionId != nil), hasTurn: \(turnId != nil), tool: \(tool ?? "nil"), textLength: \(text.count), bestEffort: \(bestEffort))"
    }
}

public enum AgentSayInvocation: Equatable, Sendable {
    case help
    case say(AgentSayArgs)
}

public enum AgentSayParser {
    public static let usageText: String = """
    Usage:
      StageHelper say --text '<persona line>' [--bot <id>] [--session <id>] [--turn <id>] [--tool <name>] [--connection-id <id>] [--quiet]

    Sends a `bubble_source: "agent_say"` persona bubble via the existing POST /event protocol.
    Defaults: --bot deepseek-harness (or ORCA_PET_STAGE_BOT), session from ORCA_AGENT_SESSION_ID /
    ORCA_SESSION_ID when present. The bubble stays pinned while the active turn is working and
    settles its dwell countdown when `done` arrives.

    """

    public static func parse(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Result<AgentSayInvocation, HookParseError> {
        var textRaw: String?
        var botRaw: String?
        var sessionRaw: String?
        var turnRaw: String?
        var toolRaw: String?
        var connectionIdRaw: String?
        var bestEffort = false

        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "-h", "--help":
                return .success(.help)
            case "--quiet", "--best-effort":
                bestEffort = true
                i += 1
            case "--text", "--say":
                guard i + 1 < arguments.count else { return .failure(.missingOptionValue) }
                textRaw = arguments[i + 1]
                i += 2
            case "--bot":
                guard i + 1 < arguments.count else { return .failure(.missingOptionValue) }
                botRaw = arguments[i + 1]
                i += 2
            case "--session", "--session-id":
                guard i + 1 < arguments.count else { return .failure(.missingOptionValue) }
                sessionRaw = arguments[i + 1]
                i += 2
            case "--turn", "--turn-id":
                guard i + 1 < arguments.count else { return .failure(.missingOptionValue) }
                turnRaw = arguments[i + 1]
                i += 2
            case "--tool":
                guard i + 1 < arguments.count else { return .failure(.missingOptionValue) }
                toolRaw = arguments[i + 1]
                i += 2
            case "--connection-id":
                guard i + 1 < arguments.count else { return .failure(.missingOptionValue) }
                connectionIdRaw = arguments[i + 1]
                i += 2
            default:
                if arg.hasPrefix("--text=") {
                    textRaw = String(arg.dropFirst("--text=".count))
                    i += 1
                } else {
                    return .failure(.unknownOption)
                }
            }
        }

        guard let rawText = textRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !rawText.isEmpty else {
            return .failure(.invalidSayText)
        }
        let transport = HookTransportPolicy.fromEnvironment(environment)
        guard !transport.portInvalid else {
            return .failure(.invalidPort)
        }
        let args = AgentSayArgs(
            text: rawText,
            bot: sanitizeBot(botRaw),
            sessionId: sanitizeIdentifier(sessionRaw),
            turnId: sanitizeIdentifier(turnRaw),
            tool: sanitizeTool(toolRaw),
            connectionId: sanitizeIdentifier(connectionIdRaw),
            bestEffort: bestEffort,
            transport: transport.policy
        )
        return .success(.say(args))
    }

    private static func sanitizeBot(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func sanitizeIdentifier(_ raw: String?) -> String? {
        guard let raw else { return nil }
        guard let cleaned = HookTextSanitizer.sanitizeIdentifier(raw), !cleaned.isEmpty else { return nil }
        return cleaned
    }

    private static func sanitizeTool(_ raw: String?) -> String? {
        guard let raw else { return nil }
        guard let cleaned = HookTextSanitizer.sanitizeLabel(raw, limit: HookLimits.maxIdentifierLength),
              !cleaned.isEmpty else { return nil }
        return cleaned
    }
}

/// Builds the backward-compatible v2 `POST /event` payload for `bubble_source: "agent_say"`.
public enum AgentSayPayloadBuilder {
    public static let defaultBotToken: String = HarnessID.deepseekHarness.rawValue

    public struct ResolvedTarget: Equatable, Sendable {
        public let harness: HarnessID
        public let botNamespace: String?
        public let source: EventSource
    }

    public static func resolveTarget(bot raw: String?, environment: [String: String]) -> ResolvedTarget {
        let candidate = raw
            ?? environment["ORCA_PET_STAGE_BOT"].flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? defaultBotToken
        let resolvedHarness = HookHarnessResolver.resolve(raw: candidate)
        if resolvedHarness != .external {
            return ResolvedTarget(
                harness: resolvedHarness,
                botNamespace: nil,
                source: resolvedHarness == .orca ? .orca : .hook
            )
        }
        // Any non-harness identifier is treated as an Orca named Bot slug (e.g. `--bot sakiko`).
        if let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: candidate) ?? BotIdNormalizer.normalize(candidate) {
            return ResolvedTarget(harness: .orca, botNamespace: slug, source: .orca)
        }
        return ResolvedTarget(harness: .external, botNamespace: nil, source: .hook)
    }

    public static func resolveSessionId(_ explicit: String?, environment: [String: String]) -> String? {
        let candidates: [String?] = [
            explicit,
            environment["ORCA_PET_STAGE_SESSION_ID"],
            environment["ORCA_AGENT_SESSION_ID"],
            environment["ORCA_SESSION_ID"]
        ]
        for candidate in candidates {
            guard let candidate else { continue }
            if let cleaned = HookTextSanitizer.sanitizeIdentifier(candidate), !cleaned.isEmpty {
                return cleaned
            }
        }
        return nil
    }

    public static func buildEvent(
        args: AgentSayArgs,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        nowMs: Int64 = HookEventNormalizer.currentEpochMs(),
        eventId: String? = nil
    ) -> Event? {
        let target = resolveTarget(bot: args.bot, environment: environment)
        let sessionId = resolveSessionId(args.sessionId, environment: environment)
        let turnId = args.turnId.flatMap { HookTextSanitizer.sanitizeIdentifier($0) }
        let activity: BotActivityKind? = {
            guard let tool = args.tool,
                  let classified = BotActivityKind.classify(toolName: tool),
                  classified != .asking else {
                return nil
            }
            return classified
        }()
        let cwdBasename = HookTextSanitizer.extractBasename(
            fromPath: FileManager.default.currentDirectoryPath,
            currentHome: environment["HOME"]
        )
        let event = Event(
            v: StageProtocol.eventVersion,
            type: .agentStatus,
            source: target.source,
            harness: target.harness,
            eventId: eventId ?? HookEventNormalizer.generateEventId(),
            occurredAtMs: nowMs,
            state: .working,
            sessionId: sessionId,
            turnId: turnId,
            activity: activity,
            cwdBasename: cwdBasename,
            connectionId: args.connectionId,
            bot: target.botNamespace,
            summary: args.text,
            bubbleSource: .agentSay
        )
        guard event.summary != nil, event.validate().isEmpty else { return nil }
        return event
    }

    public static func encodeEventPayload(
        args: AgentSayArgs,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        nowMs: Int64 = HookEventNormalizer.currentEpochMs(),
        eventId: String? = nil
    ) -> Data? {
        guard let event = buildEvent(args: args, environment: environment, nowMs: nowMs, eventId: eventId) else {
            return nil
        }
        return HookEventNormalizer.encodeEvent(event)
    }
}

// MARK: - Built-in Zero-Dependency MCP stdio Server (`StageHelper mcp`)

public struct StageSayRequest: Equatable, Sendable {
    public let text: String
    public let botId: String?

    public init(text: String, botId: String? = nil) {
        self.text = text
        self.botId = botId
    }
}

public struct StageSayResult: Equatable, Sendable {
    public let ok: Bool
    public let message: String

    public init(ok: Bool, message: String) {
        self.ok = ok
        self.message = message
    }
}

public protocol StageSayDelivering: Sendable {
    func deliver(_ request: StageSayRequest, environment: [String: String]) -> StageSayResult
}

/// Production deliverer: posts the `agent_say` event to the local loopback `/event` route.
public struct LoopbackStageSayDeliverer: StageSayDelivering {
    private let dispatcher: LoopbackHookDispatcher

    public init(dispatcher: LoopbackHookDispatcher = LoopbackHookDispatcher()) {
        self.dispatcher = dispatcher
    }

    public func deliver(_ request: StageSayRequest, environment: [String: String]) -> StageSayResult {
        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return StageSayResult(ok: false, message: "text must be a non-empty persona line")
        }
        let transport = HookTransportPolicy.fromEnvironment(environment)
        guard !transport.portInvalid else {
            return StageSayResult(ok: false, message: "invalid ORCA_PET_STAGE_PORT")
        }
        let args = AgentSayArgs(
            text: trimmed,
            bot: request.botId,
            bestEffort: true,
            transport: transport.policy
        )
        guard AgentSayPayloadBuilder.buildEvent(args: args, environment: environment) != nil else {
            return StageSayResult(ok: false, message: "text is empty after sanitization (avoid code/paths/symbols)")
        }
        let outcome = dispatcher.dispatch(
            command: .say(args),
            context: HookDispatchContext(transport: transport.policy, environment: environment)
        )
        switch outcome {
        case .delivered:
            return StageSayResult(ok: true, message: "stage_say delivered")
        case .failedFailOpen, .skippedNotConfigured:
            return StageSayResult(ok: true, message: "stage_say skipped (stage unreachable)")
        case .failedStrict(let code, let message):
            return StageSayResult(ok: false, message: "stage_say failed (\(code)): \(message)")
        }
    }
}

public enum StageMcpServer {
    public static let defaultProtocolVersion: String = "2024-11-05"
    public static let serverName: String = "orca-pet-stage"
    public static let serverVersion: String = "1.1.0"
    public static let sayToolName: String = "stage_say"
    public static let sayToolDescription: String = "在完成工作、准备向用户输出最终回答前，按需用符合你人设的口吻说一句 15–45 字自然短句显示在桌宠气泡上（不念代码/路径/符号）。Use this right before your final answer to show one short in-character line (15–45 chars) on the desktop pet bubble; never read code, paths, or symbols aloud."

    public static var sayToolDescriptor: [String: Any] {
        [
            "name": sayToolName,
            "description": sayToolDescription,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "text": [
                        "type": "string",
                        "description": "一句 15–45 字、符合你人设的自然口语短句（不含代码/路径/符号）。"
                    ],
                    "bot_id": [
                        "type": "string",
                        "description": "可选 bot 或 harness 标识；缺省沿用当前活跃桌宠。"
                    ]
                ],
                "required": ["text"],
                "additionalProperties": false
            ]
        ]
    }

    /// Handles a single newline-delimited JSON-RPC 2.0 message. Returns the JSON response line,
    /// or `nil` for notifications that must not be answered.
    public static func handleLine(
        _ line: String,
        deliverer: StageSayDelivering = LoopbackStageSayDeliverer(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data, options: []),
              let obj = raw as? [String: Any] else {
            return encodeResponse([
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": ["code": -32700, "message": "Parse error"]
            ])
        }
        guard let response = handleObject(obj, deliverer: deliverer, environment: environment) else {
            return nil
        }
        return encodeResponse(response)
    }

    public static func handleObject(
        _ obj: [String: Any],
        deliverer: StageSayDelivering = LoopbackStageSayDeliverer(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: Any]? {
        let hasID = obj.keys.contains("id")
        let idValue = obj["id"] ?? NSNull()
        func error(_ code: Int, _ message: String) -> [String: Any]? {
            guard hasID else { return nil }
            return ["jsonrpc": "2.0", "id": idValue, "error": ["code": code, "message": message]]
        }
        guard let method = obj["method"] as? String, !method.isEmpty else {
            return error(-32600, "Invalid Request")
        }
        guard obj["jsonrpc"] as? String == "2.0" else {
            return error(-32600, "Invalid Request")
        }
        let params = obj["params"] as? [String: Any] ?? [:]

        // Notifications (no id) never receive a response.
        if method.hasPrefix("notifications/") {
            return nil
        }

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let version = (requested?.isEmpty == false) ? requested! : defaultProtocolVersion
            guard hasID else { return nil }
            return [
                "jsonrpc": "2.0",
                "id": idValue,
                "result": [
                    "protocolVersion": version,
                    "capabilities": [
                        "tools": ["listChanged": false]
                    ],
                    "serverInfo": [
                        "name": serverName,
                        "version": serverVersion
                    ]
                ]
            ]

        case "ping":
            guard hasID else { return nil }
            return ["jsonrpc": "2.0", "id": idValue, "result": [:] as [String: Any]]

        case "tools/list":
            guard hasID else { return nil }
            return [
                "jsonrpc": "2.0",
                "id": idValue,
                "result": ["tools": [sayToolDescriptor]]
            ]

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return error(-32602, "Invalid params: missing tool name")
            }
            guard toolName == sayToolName else {
                return error(-32602, "Unknown tool: \(toolName)")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            guard let rawText = arguments["text"] as? String else {
                return toolResult(id: idValue, hasID: hasID, ok: false, message: "text is required")
            }
            let botId: String? = {
                guard let raw = arguments["bot_id"] as? String else { return nil }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }()
            let outcome = deliverer.deliver(
                StageSayRequest(text: rawText, botId: botId),
                environment: environment
            )
            return toolResult(id: idValue, hasID: hasID, ok: outcome.ok, message: outcome.message)

        default:
            return error(-32601, "Method not found: \(method)")
        }
    }

    private static func toolResult(id: Any, hasID: Bool, ok: Bool, message: String) -> [String: Any]? {
        guard hasID else { return nil }
        return [
            "jsonrpc": "2.0",
            "id": id,
            "result": [
                "content": [
                    ["type": "text", "text": message]
                ],
                "isError": !ok
            ]
        ]
    }

    private static func encodeResponse(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Internal error"}}"#
        }
        return text
    }
}

/// Blocking newline-delimited stdio loop used by `StageHelper mcp`.
public enum StageMcpStdio {
    public static func run(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        deliverer: StageSayDelivering = LoopbackStageSayDeliverer(),
        readLine: () -> String? = { Swift.readLine(strippingNewline: true) },
        writeLine: (String) -> Void = { line in
            let bytes = Array((line + "\n").utf8)
            FileHandle.standardOutput.write(Data(bytes))
        }
    ) -> Int32 {
        while let line = readLine() {
            guard let response = StageMcpServer.handleLine(line, deliverer: deliverer, environment: environment) else {
                continue
            }
            writeLine(response)
        }
        return 0
    }
}
