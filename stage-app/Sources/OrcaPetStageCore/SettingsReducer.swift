import Foundation

// MARK: - Launch At Login State

public enum LaunchAtLoginState: String, Equatable, Sendable {
    case enabled = "enabled"
    case disabled = "disabled"
    case requiresApproval = "requires_approval"
    case notFound = "not_found"
    case managedByLaunchAgent = "managed_by_launch_agent"
    case error = "error"

    public var isManagedByLaunchAgent: Bool {
        self == .managedByLaunchAgent
    }

    public var canToggle: Bool {
        self != .managedByLaunchAgent
    }

    /// True when startup is enabled, pending approval, or managed externally by a LaunchAgent.
    public var isToggleOn: Bool {
        self == .enabled || self == .requiresApproval || self == .managedByLaunchAgent
    }
}

// MARK: - Defense-in-Depth Redaction

/// Redacts home paths, bearer headers, common secret prefixes, and sensitive JSON field values
/// before displaying integration diffs or copying diagnostics.
public enum SettingsDiffRedactor {
    private static let keyValueRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)("?(?:token|secret|password|api_key|apikey|authorization|credential|private_key|cookie|access_key|x-orca-pet-token|tts_speak_command|ttsspeakcommand)"?\s*[:=]\s*)"([^"]*)""#
    )
    private static let bearerRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)\b(bearer\s+)[A-Za-z0-9._\-~+/]+=*"#
    )
    private static let secretPrefixRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b(?:sk-[A-Za-z0-9_\-]{8,}|ghp_[A-Za-z0-9]{10,}|gho_[A-Za-z0-9]{10,}|github_pat_[A-Za-z0-9_]{10,}|xoxb-[A-Za-z0-9\-]{8,}|xoxp-[A-Za-z0-9\-]{8,}|AKIA[0-9A-Z]{12,})\b"#
    )
    private static let unixHomeRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:/Users/[^/\s"'<>|:]+|/home/[^/\s"'<>|:]+)"#
    )
    private static let winHomeRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[A-Za-z]:\\Users\\[^\\\s"'<>|:]+"#
    )
    private static let urlRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"https?://[^\s"'<>|]+"#
    )

    public static func redact(_ raw: String, redactURLs: Bool = false) -> String {
        var out = raw
        if let unixHomeRegex {
            let ns = out as NSString
            out = unixHomeRegex.stringByReplacingMatches(
                in: out,
                options: [],
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "~"
            )
        }
        if let winHomeRegex {
            let ns = out as NSString
            out = winHomeRegex.stringByReplacingMatches(
                in: out,
                options: [],
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "~"
            )
        }
        if let bearerRegex {
            let ns = out as NSString
            out = bearerRegex.stringByReplacingMatches(
                in: out,
                options: [],
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "$1[redacted]"
            )
        }
        if let keyValueRegex {
            let ns = out as NSString
            out = keyValueRegex.stringByReplacingMatches(
                in: out,
                options: [],
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "$1\"[redacted]\""
            )
        }
        if let secretPrefixRegex {
            let ns = out as NSString
            out = secretPrefixRegex.stringByReplacingMatches(
                in: out,
                options: [],
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[redacted]"
            )
        }
        if redactURLs, let urlRegex {
            let ns = out as NSString
            out = urlRegex.stringByReplacingMatches(
                in: out,
                options: [],
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[url-redacted]"
            )
        }
        return out
    }

    public static func redactPath(_ raw: String) -> String {
        PathRedactor.redact(redact(raw))
    }

    public static func redact(plan: IntegrationPlan) -> IntegrationPlan {
        let safeFiles = plan.files.map { file in
            IntegrationFileChange(
                targetPath: redactPath(file.targetPath),
                changeKind: file.changeKind,
                backupPath: file.backupPath.map { redactPath($0) },
                unifiedDiff: redact(file.unifiedDiff),
                preservesExistingEntries: file.preservesExistingEntries
            )
        }
        return IntegrationPlan(
            planId: plan.planId,
            harness: plan.harness,
            operation: plan.operation,
            createdAtMs: plan.createdAtMs,
            stableHelperPath: redactPath(plan.stableHelperPath),
            files: safeFiles,
            requiresUserTrustStep: plan.requiresUserTrustStep,
            trustInstruction: plan.trustInstruction.map { redact($0) },
            bridgeNote: plan.bridgeNote.map { redact($0) },
            expectedConnectionId: plan.expectedConnectionId,
            handshakeRequired: plan.handshakeRequired,
            warnings: plan.warnings.map { redact($0) }
        )
    }
}

// MARK: - Minimal Bilingual Copy

public enum SettingsStrings {
    public static func windowTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "宠物设置" : "Pet Settings"
    }

    public static func tabTitle(_ tab: SettingsTab, lang: StageLanguage) -> String {
        switch tab {
        case .pets: return lang == .zh ? "宠物" : "Pets"
        case .behavior: return lang == .zh ? "行为" : "Behavior"
        case .advanced: return lang == .zh ? "高级" : "Advanced"
        }
    }

    public static func onboardingTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "先接入一个 AI 工具" : "Connect an AI tool to start"
    }

    public static func onboardingSubtitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "首个真实事件到达后变绿。" : "Turns green on first real event."
    }

    public static func onboardingSkip(_ lang: StageLanguage) -> String {
        lang == .zh ? "暂不" : "Not now"
    }

    public static func onboardingCompleted(_ lang: StageLanguage) -> String {
        lang == .zh ? "已接到首个真实事件。" : "First real event verified."
    }

    public static func pausedBanner(_ lang: StageLanguage) -> String {
        lang == .zh ? "已暂停 · 仍可编辑" : "Paused · Still editable"
    }

    public static func resume(_ lang: StageLanguage) -> String {
        lang == .zh ? "恢复" : "Resume"
    }

    public static func connect(_ lang: StageLanguage) -> String {
        lang == .zh ? "接入" : "Connect"
    }

    public static func fix(_ lang: StageLanguage) -> String {
        lang == .zh ? "修复" : "Fix"
    }

    public static func waiting(_ lang: StageLanguage) -> String {
        lang == .zh ? "等待事件" : "Waiting"
    }

    public static func connected(_ lang: StageLanguage) -> String {
        lang == .zh ? "已连接" : "Connected"
    }

    public static func notConnected(_ lang: StageLanguage) -> String {
        lang == .zh ? "未接入" : "Not connected"
    }

    public static func notDetected(_ lang: StageLanguage) -> String {
        lang == .zh ? "未检测到" : "Not found"
    }

    public static func detected(_ lang: StageLanguage) -> String {
        lang == .zh ? "已检测到" : "Detected"
    }

    public static func errorLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "异常" : "Error"
    }

    public static func skinButton(_ lang: StageLanguage) -> String {
        lang == .zh ? "换装" : "Skin"
    }

    public static func autoSkinLabel(resolvedName: String, lang: StageLanguage) -> String {
        lang == .zh ? "自动（\(resolvedName)）" : "Auto (\(resolvedName))"
    }

    public static func builtInPixelLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "内置像素" : "Built-in pixel"
    }

    public static func preinstalledBadge(_ lang: StageLanguage) -> String {
        lang == .zh ? "预装" : "Built-in"
    }

    public static func customPackBadge(_ lang: StageLanguage) -> String {
        lang == .zh ? "素材" : "Pack"
    }

    public static func skinPickerTitle(harnessName: String, lang: StageLanguage) -> String {
        lang == .zh ? "为 \(harnessName) 选择形象" : "Choose skin for \(harnessName)"
    }

    public static func done(_ lang: StageLanguage) -> String {
        lang == .zh ? "完成" : "Done"
    }

    public static func cancel(_ lang: StageLanguage) -> String {
        lang == .zh ? "取消" : "Cancel"
    }

    public static func recheck(_ lang: StageLanguage) -> String {
        lang == .zh ? "复核" : "Re-check"
    }

    public static func backupAndApply(_ lang: StageLanguage) -> String {
        lang == .zh ? "备份并应用" : "Backup & Apply"
    }

    public static func backupAndUninstall(_ lang: StageLanguage) -> String {
        lang == .zh ? "备份并卸载" : "Backup & Uninstall"
    }

    public static func backupNotice(_ lang: StageLanguage) -> String {
        lang == .zh ? "写入前会保存 0600 私有备份。" : "A private 0600 backup is saved before writing."
    }

    public static func previewInstallTitle(harnessName: String, lang: StageLanguage) -> String {
        lang == .zh ? "接入 \(harnessName)" : "Connect \(harnessName)"
    }

    public static func previewUninstallTitle(harnessName: String, lang: StageLanguage) -> String {
        lang == .zh ? "卸载 \(harnessName) Hook" : "Uninstall \(harnessName) Hook"
    }

    public static func noChangesNeeded(_ lang: StageLanguage) -> String {
        lang == .zh ? "配置已是最新，无需改动。" : "Already up to date. No file changes needed."
    }

    public static func codexTrustHint(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "在 Codex 运行 /hooks 并信任。"
            : "Run /hooks in Codex to trust."
    }

    public static func dshBridgeMissingHint(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "需安装 @deepseek-ai/dsh-hooks-codex 加载 hooks.json。"
            : "Install @deepseek-ai/dsh-hooks-codex to load hooks.json."
    }

    public static func dshBridgeDetectedHint(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "已检测到 @deepseek-ai/dsh-hooks-codex。"
            : "@deepseek-ai/dsh-hooks-codex detected."
    }

    public static func pinAlwaysVisible(_ lang: StageLanguage) -> String {
        lang == .zh ? "始终显示" : "Always show"
    }

    public static func proxyBotMenu(_ lang: StageLanguage) -> String {
        lang == .zh ? "代演" : "Stand-in"
    }

    public static func proxyNone(_ lang: StageLanguage) -> String {
        lang == .zh ? "无（恢复默认）" : "None (default)"
    }

    public static func uninstallHook(_ lang: StageLanguage) -> String {
        lang == .zh ? "卸载 Hook" : "Uninstall Hook"
    }

    public static func jumpToApp(_ lang: StageLanguage) -> String {
        lang == .zh ? "跳到应用" : "Jump to App"
    }

    public static func orcaSplitBots(_ lang: StageLanguage) -> String {
        lang == .zh ? "分开显示具名 Bot" : "Split named bots"
    }

    public static func orcaNamedBotsEmpty(_ lang: StageLanguage) -> String {
        lang == .zh ? "暂无具名 Bot" : "No named bots yet"
    }

    // Behavior tab (strictly 4 main controls)
    public static func displayLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "显示位置" : "Appear"
    }

    public static func displayFollow(_ lang: StageLanguage) -> String {
        lang == .zh ? "跟着对应的 AI 应用" : "Follow AI apps"
    }

    public static func displayDesktop(_ lang: StageLanguage) -> String {
        lang == .zh ? "一直在桌面上" : "Always on desktop"
    }

    public static func alertsLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "提示音" : "Alerts"
    }

    public static func alertAsking(_ lang: StageLanguage) -> String {
        lang == .zh ? "需要我时" : "When waiting"
    }

    public static func alertDone(_ lang: StageLanguage) -> String {
        lang == .zh ? "完成时也提醒" : "When done"
    }

    public static func voiceLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "语音" : "Voice"
    }

    public static func voiceOption(_ mode: VoiceMode, lang: StageLanguage) -> String {
        switch mode {
        case .off: return lang == .zh ? "关" : "Off"
        case .system: return lang == .zh ? "系统语音" : "System"
        case .custom: return lang == .zh ? "自定义…" : "Custom…"
        }
    }

    public static func customVoicePlaceholder(_ lang: StageLanguage) -> String {
        lang == .zh ? "本机 URL 或无 shell 命令" : "Loopback URL or argv command"
    }

    public static func saveCustomVoice(_ lang: StageLanguage) -> String {
        lang == .zh ? "保存" : "Save"
    }

    public static func ttsConfirmTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "确认本地语音命令" : "Confirm local voice command"
    }

    public static func ttsConfirmButton(_ lang: StageLanguage) -> String {
        lang == .zh ? "确认并信任此版本" : "Confirm & Trust"
    }

    public static func ttsRemoveCommand(_ lang: StageLanguage) -> String {
        lang == .zh ? "移除命令" : "Remove"
    }

    public static func ttsSelfReportedWarning(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "配置文件自报哈希不会被自动信任，请核对后本地确认。"
            : "Self-reported config hashes are never trusted without local confirmation."
    }

    public static func ttsNoShellNote(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "直接按参数执行，禁 shell、重定向与事件触发。"
            : "Runs as direct argv only. No shell, redirects, or event triggers."
    }

    public static func launchAtLoginLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "登录时启动" : "Launch at login"
    }

    public static func launchAtLoginNeedsApproval(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "请在系统设置 → 通用 → 登录项中允许。"
            : "Allow in System Settings > General > Login Items."
    }

    public static func launchAtLoginNotFound(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "当前未从 .app 包启动，无法注册登录项。"
            : "Run from the installed .app bundle to enable."
    }

    public static func launchAtLoginManagedByLaunchAgent(_ lang: StageLanguage) -> String {
        lang == .zh ? "由 LaunchAgent 管理" : "Managed by LaunchAgent"
    }

    // Advanced tab
    public static func openConfig(_ lang: StageLanguage) -> String {
        lang == .zh ? "打开配置文件" : "Open config.json"
    }

    public static func configFieldDocs(_ lang: StageLanguage) -> String {
        lang == .zh ? "字段说明" : "Field Docs"
    }

    public static func configFieldDocsTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "config.json 字段说明（v2）" : "config.json Reference (v2)"
    }

    public static func openLocalConfigDocs(_ lang: StageLanguage) -> String {
        lang == .zh ? "打开 docs/config.md" : "Open docs/config.md"
    }

    public static func openPetsDir(_ lang: StageLanguage) -> String {
        lang == .zh ? "打开素材目录" : "Open pet assets"
    }

    public static func copyDiagnostics(_ lang: StageLanguage) -> String {
        lang == .zh ? "复制诊断信息" : "Copy diagnostics"
    }

    public static func copied(_ lang: StageLanguage) -> String {
        lang == .zh ? "已复制" : "Copied"
    }

    public static func uninstallAll(_ lang: StageLanguage) -> String {
        lang == .zh ? "卸载全部 Hook" : "Uninstall all hooks"
    }

    public static func resetState(_ lang: StageLanguage) -> String {
        lang == .zh ? "重置状态" : "Reset state"
    }

    public static func confirmUninstallAllTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "确认卸载全部 Hook？" : "Uninstall all hooks?"
    }

    public static func confirmUninstallAllBody(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "会先备份受影响文件，并仅移除本工具写入的条目。"
            : "Affected files are backed up first. Only managed entries are removed."
    }

    public static func confirmResetTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "确认重置状态？" : "Reset all state?"
    }

    public static func confirmResetBody(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "清空宠物位置、隐藏和临时会话状态，不删除配置与素材。"
            : "Clears positions, hidden flags, and session state. Keeps config and assets."
    }

    public static func relativeTime(sinceMs: Int64?, nowMs: Int64, lang: StageLanguage) -> String? {
        guard let sinceMs, sinceMs > 0 else { return nil }
        let deltaSec = max(0, (nowMs - sinceMs) / 1000)
        if deltaSec < 60 {
            return lang == .zh ? "刚刚" : "just now"
        }
        let mins = deltaSec / 60
        if mins < 60 {
            return lang == .zh ? "\(mins) 分钟前" : "\(mins)m ago"
        }
        let hours = mins / 60
        if hours < 24 {
            return lang == .zh ? "\(hours) 小时前" : "\(hours)h ago"
        }
        let days = hours / 24
        return lang == .zh ? "\(days) 天前" : "\(days)d ago"
    }
}

// MARK: - Safe Diagnostics Formatter

public enum SettingsDiagnosticsFormatter {
    public static func format(
        snapshot: Snapshot,
        statuses: [HarnessID: HookToolStatus],
        language: StageLanguage,
        voiceMode: VoiceMode,
        customTTSConfigured: Bool,
        ttsCommandConfirmed: Bool,
        launchAtLoginState: LaunchAtLoginState
    ) -> String {
        var lines: [String] = [
            "orca-pet-stage diagnostics",
            "version: 0.5.0",
            "language: \(language.rawValue)",
            "runtime_state: \(snapshot.runtimeState.rawValue)",
            "port: \(snapshot.diagnostics.port)",
            "token_health: \(snapshot.diagnostics.tokenHealth.rawValue)",
            "uptime_sec: \(Int(snapshot.diagnostics.uptimeSec.rounded()))",
            "config_path: \(SettingsDiffRedactor.redactPath(snapshot.diagnostics.configPathDisplay))",
            "pet_assets_count: \(snapshot.diagnostics.petAssetsCount)",
            "using_procedural_fallback: \(snapshot.diagnostics.usingProceduralFallback)",
            "connected_harnesses: \(snapshot.connectedHarnessCount)",
            "active_sessions: \(snapshot.totalActiveSessions)",
            "voice_mode: \(voiceMode.rawValue)",
            "custom_tts_configured: \(customTTSConfigured)",
            "tts_command_trusted: \(ttsCommandConfirmed)",
            "launch_at_login: \(launchAtLoginState.rawValue)"
        ]
        if let err = snapshot.diagnostics.lastConfigError, !err.isEmpty {
            lines.append("last_config_error: \(SettingsDiffRedactor.redact(err, redactURLs: true))")
        }
        lines.append("harnesses:")
        for harness in HarnessID.sevenTools {
            let snap = snapshot.harnesses.first(where: { $0.harness == harness })
            let st = statuses[harness]
            let detected = st?.detected ?? snap?.detected ?? false
            let conn = st?.connection ?? snap?.connection
            let connState = conn?.state.rawValue ?? ConnectionState.notConnected.rawValue
            let verified = conn?.isHandshakeVerified ?? false
            var parts: [String] = [
                "  - \(harness.rawValue): detected=\(detected)",
                "state=\(connState)",
                "verified=\(verified)"
            ]
            if let lastEvent = conn?.lastEventAtMs {
                parts.append("last_event_ms=\(lastEvent)")
            }
            if harness == .deepseekHarness, let bridge = st?.bridgeDetected {
                parts.append("bridge_detected=\(bridge)")
            }
            if let code = conn?.errorCode, !code.isEmpty {
                parts.append("error_code=\(code)")
            }
            lines.append(parts.joined(separator: " "))
        }
        if let orca = snapshot.harnesses.first(where: { $0.harness == .orca }),
           orca.detected || !orca.namedBots.isEmpty || orca.connection.isHandshakeVerified {
            lines.append("  - orca: detected=\(orca.detected) state=\(orca.connection.state.rawValue) verified=\(orca.connection.isHandshakeVerified) split=\(snapshot.orcaSplitNamedBots) named_bots=\(orca.namedBots.count)")
        }
        return SettingsDiffRedactor.redact(lines.joined(separator: "\n"), redactURLs: true)
    }
}

// MARK: - Skin & Card View State Models

public struct SkinOptionItem: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        case auto(resolvedName: String)
        case procedural
        case preinstalled(harness: HarnessID)
        case preinstalledModel(assetId: String)
        case userPack
    }

    public let id: String
    public let kind: Kind
    public let displayName: String
    public let badgeText: String?
    public let packIdForIntent: String?
    public let isSelected: Bool
    public let isResolvedAutoTarget: Bool

    public init(
        id: String,
        kind: Kind,
        displayName: String,
        badgeText: String? = nil,
        packIdForIntent: String?,
        isSelected: Bool,
        isResolvedAutoTarget: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.badgeText = badgeText
        self.packIdForIntent = packIdForIntent
        self.isSelected = isSelected
        self.isResolvedAutoTarget = isResolvedAutoTarget
    }
}

public struct ProxyBotOption: Equatable, Identifiable, Sendable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

public struct HarnessCardViewState: Equatable, Identifiable, Sendable {
    public var id: HarnessID { harness }
    public let harness: HarnessID
    public let displayName: String
    public let accentColorHex: String
    public let detected: Bool
    public let connection: HarnessConnectionSnapshot
    public let urgency: UrgencyLevel
    public let activeSessionCount: Int
    public let selectedPetPackId: String?
    public let assignedSelectionId: String
    public let assignedPetPackId: String
    public let assignedPetName: String
    public let autoResolvedPetName: String
    public let isProcedural: Bool
    public let proxyBotId: String?
    public let pinnedAlwaysVisible: Bool
    public let hostBinding: HostBinding?
    public let configInstalled: Bool
    public let needsMigration: Bool
    public let hasConflict: Bool
    public let bridgeDetected: Bool?
    public let trustInstruction: String?
    public let bridgeNote: String?
    public let statusText: String
    public let primaryActionTitle: String
    public let canUninstallHook: Bool
    public let canJumpToApp: Bool

    public var isHandshakeVerified: Bool {
        connection.isHandshakeVerified
    }
}

public struct OrcaCardViewState: Equatable, Sendable {
    public let detected: Bool
    public let connection: HarnessConnectionSnapshot
    public let splitNamedBots: Bool
    public let namedBots: [NamedBotSnapshot]
    public let activeSessionCount: Int
    public let statusText: String
}

public struct IntegrationPreviewModalState: Equatable, Sendable {
    public let plan: IntegrationPlan
    public let isApplying: Bool
    public let isRechecking: Bool
    public let errorMessage: String?
    public let bridgeDetected: Bool?

    public init(
        plan: IntegrationPlan,
        isApplying: Bool = false,
        isRechecking: Bool = false,
        errorMessage: String? = nil,
        bridgeDetected: Bool? = nil
    ) {
        self.plan = SettingsDiffRedactor.redact(plan: plan)
        self.isApplying = isApplying
        self.isRechecking = isRechecking
        self.errorMessage = errorMessage
        self.bridgeDetected = bridgeDetected
    }
}

/// Explicit local confirmation card binding the displayed command text to the live `config.json` revision.
/// Self-reported hashes inside `config.json` are informational only and never grant trust by themselves.
public struct PendingTTSConfirmation: Equatable, Sendable {
    public let command: String
    public let commandSHA256: String
    public let displayedRevision: FileRevision?
    public let configPathDisplay: String
    public let validationError: TTSValidationError?
    public let selfReportedHashMatched: Bool
    public let errorMessage: String?

    public init(
        command: String,
        commandSHA256: String,
        displayedRevision: FileRevision?,
        configPathDisplay: String,
        validationError: TTSValidationError?,
        selfReportedHashMatched: Bool,
        errorMessage: String? = nil
    ) {
        self.command = command
        self.commandSHA256 = commandSHA256
        self.displayedRevision = displayedRevision
        self.configPathDisplay = SettingsDiffRedactor.redactPath(configPathDisplay)
        self.validationError = validationError
        self.selfReportedHashMatched = selfReportedHashMatched
        self.errorMessage = errorMessage
    }

    public var revisionSummary: String {
        guard let rev = displayedRevision else { return "unavailable" }
        return "sha256:\(rev.sha256.prefix(12)) · inode:\(rev.inode) · \(rev.size)B"
    }
}

public struct SettingsConfigFieldDoc: Equatable, Identifiable, Sendable {
    public var id: String { key }
    public let key: String
    public let typeText: String
    public let defaultText: String
    public let description: String

    public init(key: String, typeText: String, defaultText: String, description: String) {
        self.key = key
        self.typeText = typeText
        self.defaultText = defaultText
        self.description = description
    }

    /// Built-in bilingual field documentation for `config.json` v2 (works offline without repo checkout).
    public static func allFields(language: StageLanguage) -> [SettingsConfigFieldDoc] {
        let zh = (language == .zh)
        return [
            .init(key: "schemaVersion", typeText: "Int", defaultText: "2", description: zh ? "配置格式版本；高于当前版本时只读不覆盖。" : "Config schema version; newer versions stay read-only."),
            .init(key: "displayMode", typeText: "follow | desktop", defaultText: "follow", description: zh ? "跟随对应 AI 应用窗口，或始终留在桌面。" : "Follow active AI app windows or stay on desktop."),
            .init(key: "paused / pauseUntil", typeText: "Bool / Double?", defaultText: "false / null", description: zh ? "可恢复暂停及可选自动恢复时间戳（秒）。" : "Recoverable pause state and optional epoch resume time."),
            .init(key: "pinnedBots", typeText: "[String]", defaultText: "[]", description: zh ? "始终显示的工具或具名 Bot ID 列表。" : "Tool or named-bot IDs pinned always visible."),
            .init(key: "botPets", typeText: "Map<String, String>", defaultText: "{}", description: zh ? "按工具/Bot 指定形象包 ID 或内置像素。" : "Per-tool or bot skin pack ID (empty = auto)."),
            .init(key: "botColors", typeText: "Map<String, #RRGGBB>", defaultText: "{}", description: zh ? "覆盖默认强调色。" : "Optional accent color overrides."),
            .init(key: "askingSoundEnabled", typeText: "Bool", defaultText: "true", description: zh ? "等待你确认时播放提示音。" : "Play chime when an agent waits on you."),
            .init(key: "doneSoundEnabled", typeText: "Bool", defaultText: "false", description: zh ? "任务完成时播放提示音。" : "Play chime when an agent finishes."),
            .init(key: "voiceMode", typeText: "off | system | custom", defaultText: "off", description: zh ? "点击语音模式：关闭、系统语音或自定义。" : "Voice mode: off, system speech, or custom."),
            .init(key: "ttsSpeakUrl / ttsStatusUrl", typeText: "String?", defaultText: "null", description: zh ? "仅本机回环 HTTP TTS 接口（禁重定向）。" : "Loopback HTTP TTS endpoints (no redirects)."),
            .init(key: "ttsSpeakCommand", typeText: "String?", defaultText: "null", description: zh ? "无 shell 的直接参数命令，须经本地绑定版本确认。" : "Direct-argv command; requires local revision-bound trust."),
            .init(key: "allowNonLoopbackTts", typeText: "Bool", defaultText: "false", description: zh ? "仅限本地配置文件显式放行非回环 TTS 地址。" : "Local-only flag to allow non-loopback TTS URLs."),
            .init(key: "petsDirs", typeText: "[String]", defaultText: "[\"~/.config/orca-pet-stage/pets\"]", description: zh ? "用户自定义宠物素材扫描目录。" : "User pet asset scan directories."),
            .init(key: "customHostApps", typeText: "[String]", defaultText: "[]", description: zh ? "本地允许跟踪的额外宿主 Bundle ID 白名单。" : "Local-only extra host bundle ID allowlist."),
            .init(key: "language", typeText: "auto | en | zh", defaultText: "auto", description: zh ? "界面与气泡语言，默认跟随系统。" : "UI and bubble language (follows system by default)."),
            .init(key: "spriteScale", typeText: "Double (0.5–2.0)", defaultText: "1.0", description: zh ? "宠物缩放倍率（隐藏智能默认）。" : "Sprite scale factor (hidden smart default)."),
            .init(key: "bubbleDurationSec", typeText: "Double (3–15)", defaultText: "7.0", description: zh ? "气泡停留秒数（隐藏智能默认）。" : "Bubble display seconds (hidden smart default)."),
            .init(key: "edgePeekEnabled", typeText: "Bool", defaultText: "true", description: zh ? "拖至屏幕边缘自动半身探头。" : "Snap dragged pets to screen edges to peek."),
            .init(key: "hideInFullscreen", typeText: "Bool", defaultText: "true", description: zh ? "非宿主全屏时自动隐藏。" : "Hide when non-host windows enter fullscreen."),
            .init(key: "optionPassthroughEnabled", typeText: "Bool", defaultText: "true", description: zh ? "按住 Option 临时穿透点击。" : "Hold Option for temporary click-through."),
            .init(key: "interactionEffectsEnabled", typeText: "Bool", defaultText: "true", description: zh ? "启用跨 Bot 交接连线与互动。" : "Show handoff links and collaboration cues."),
            .init(key: "crosspetBridgeEnabled / Dir", typeText: "Bool / String", defaultText: "false / /tmp/crosspet", description: zh ? "可选只读 CrossPet 状态目录监听（本地专用）。" : "Optional read-only CrossPet directory listener.")
        ]
    }
}

public enum SettingsWindowClosePolicy {
    /// Evaluates whether a close request should proceed and whether the local key monitor must be removed.
    /// Reads `windowIsVisible` after `onShouldClose` runs so callbacks that hide the window clean up the monitor immediately.
    public static func evaluate(
        windowIsVisible: () -> Bool,
        onShouldClose: (() -> Bool)?
    ) -> (shouldClose: Bool, shouldRemoveKeyMonitor: Bool) {
        let shouldClose = onShouldClose?() ?? true
        return (shouldClose: shouldClose, shouldRemoveKeyMonitor: shouldClose || !windowIsVisible())
    }
}

public enum ConfirmationDialogKind: Equatable, Sendable {
    case uninstallAllIntegrations(affectedPaths: [String])
    case resetAllState
    case configFieldDocs
}

public struct SettingsErrorBanner: Equatable, Identifiable, Sendable {
    public enum Source: Equatable, Sendable {
        case config
        case token
        case integration(HarnessID)
        case tts
        case launchAtLogin
        case action
    }

    public enum RecoveryAction: Equatable, Sendable {
        case openConfig
        case copyDiagnostics
        case recheckIntegration(HarnessID)
        case retryLoginItem
        case reviewPendingTTS
    }

    public let id: String
    public let source: Source
    public let message: String
    public let recoveryAction: RecoveryAction?

    public init(id: String, source: Source, message: String, recoveryAction: RecoveryAction? = nil) {
        self.id = id
        self.source = source
        self.message = SettingsDiffRedactor.redact(message)
        self.recoveryAction = recoveryAction
    }
}

// MARK: - Complete View State

public struct SettingsViewState: Equatable, Sendable {
    public var selectedTab: SettingsTab = .pets
    public var focusedHarness: HarnessID? = nil
    public var language: StageLanguage = .en
    public var runtimeState: StageRuntimeState = .running
    public var pausedUntilMs: Int64? = nil
    public var nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())

    public var firstRunOnboardingNeeded: Bool = true
    public var onboardingDismissed: Bool = false
    public var onboardingCompletedJustNow: Bool = false

    public var harnessCards: [HarnessCardViewState] = []
    public var orcaCard: OrcaCardViewState? = nil
    public var orcaExpanded: Bool = false
    public var orcaSplitNamedBots: Bool = true
    public var availableProxyBots: [ProxyBotOption] = []

    // Behavior tab (strictly 4 main controls)
    public var followHostApps: Bool = true
    public var askingSoundEnabled: Bool = true
    public var doneSoundEnabled: Bool = false
    public var voiceMode: VoiceMode = .off
    public var customVoiceDraft: String = ""
    public var customVoiceSavedSummary: String? = nil
    public var customVoiceValidationError: String? = nil
    public var pendingTTSConfirmation: PendingTTSConfirmation? = nil
    public var ttsCommandTrusted: Bool = false
    public var launchAtLoginState: LaunchAtLoginState = .disabled

    // Advanced tab
    public var configPathDisplay: String = "~/.config/orca-pet-stage/config.json"
    public var petsDirectoryDisplay: String = "~/.config/orca-pet-stage/pets"
    public var diagnosticsCopiedFeedback: Bool = false

    // Transient modals & persistent errors (zero auto-dismiss)
    public var integrationPreview: IntegrationPreviewModalState? = nil
    public var skinPickerHarness: HarnessID? = nil
    public var skinOptions: [SkinOptionItem] = []
    public var confirmationDialog: ConfirmationDialogKind? = nil
    public var configErrorMessage: String? = nil
    public var tokenHealth: TokenHealth = .ok
    public var loginItemErrorMessage: String? = nil
    public var ttsErrorMessage: String? = nil
    public var actionErrorMessage: String? = nil
    public var currentConfigRevision: FileRevision? = nil
    public var currentConfigTTSCommand: String? = nil
    public var persistentErrors: [SettingsErrorBanner] = []

    public var isPausedOrDisabled: Bool {
        runtimeState == .paused || runtimeState == .disabled
    }

    public var showOnboardingBanner: Bool {
        firstRunOnboardingNeeded && !onboardingDismissed
    }

    public var connectedCount: Int {
        harnessCards.filter(\.isHandshakeVerified).count + ((orcaCard?.connection.isHandshakeVerified == true) ? 1 : 0)
    }

    public var hasAnyDetectedTool: Bool {
        harnessCards.contains(where: \.detected) || (orcaCard != nil)
    }

    public init() {}
}

// MARK: - Actions & Side Effects

public struct SettingsSkinDescriptor: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let isPreinstalled: Bool
    public let preinstalledHarness: HarnessID?
    public let modelAssetId: String?

    public init(
        id: String,
        displayName: String,
        isPreinstalled: Bool,
        preinstalledHarness: HarnessID? = nil,
        modelAssetId: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.isPreinstalled = isPreinstalled
        self.preinstalledHarness = preinstalledHarness
        self.modelAssetId = modelAssetId
    }
}

public struct SettingsHarnessSkinInfo: Equatable, Sendable {
    public let assignedPackId: String
    public let assignedSelectionId: String
    public let assignedPetName: String
    public let autoResolvedPetName: String
    public let isProcedural: Bool
    public let accentColorHex: String

    public init(
        assignedPackId: String,
        assignedSelectionId: String? = nil,
        assignedPetName: String,
        autoResolvedPetName: String,
        isProcedural: Bool,
        accentColorHex: String
    ) {
        self.assignedPackId = assignedPackId
        self.assignedSelectionId = assignedSelectionId ?? assignedPackId
        self.assignedPetName = assignedPetName
        self.autoResolvedPetName = autoResolvedPetName
        self.isProcedural = isProcedural
        self.accentColorHex = accentColorHex
    }
}

public enum SettingsUIAction: Equatable, Sendable {
    case openWindow(tab: SettingsTab, focusHarness: HarnessID?)
    case selectTab(SettingsTab)
    case dismissOnboarding
    case resumeStage

    case syncData(
        snapshot: Snapshot?,
        config: StageConfig,
        configRevision: FileRevision?,
        configError: String?,
        statuses: [HarnessID: HookToolStatus],
        skinInfoByHarness: [HarnessID: SettingsHarnessSkinInfo],
        proxyBots: [ProxyBotOption],
        ttsCommandTrusted: Bool,
        launchAtLoginState: LaunchAtLoginState,
        nowMs: Int64
    )

    // Pets tab
    case openSkinPicker(harness: HarnessID, options: [SettingsSkinDescriptor])
    case closeSkinPicker
    case selectSkin(harness: HarnessID, packId: String?)
    case setProxyBot(harness: HarnessID, botId: String?)
    case setPinnedAlwaysVisible(harness: HarnessID, pinned: Bool)
    case toggleOrcaExpanded
    case setOrcaSplitNamedBots(Bool)
    case jumpToApp(harness: HarnessID)

    // Integration preview/apply flow
    case requestIntegrationPreview(harness: HarnessID, operation: IntegrationOperation)
    case integrationPreviewLoaded(plan: IntegrationPlan, bridgeDetected: Bool?)
    case integrationPreviewFailed(harness: HarnessID, message: String)
    case recheckIntegrationPreview
    case cancelIntegrationPreview
    case confirmApplyIntegration
    case integrationApplyFinished(result: IntegrationApplyResult)

    // Behavior tab (4 main controls)
    case setFollowHostApps(Bool)
    case setAlerts(askingSound: Bool, doneSound: Bool)
    case setVoiceMode(VoiceMode)
    case updateCustomVoiceDraft(String)
    case saveCustomVoice
    case confirmPendingTTSCommand
    case removePendingTTSCommand
    case setLaunchAtLogin(Bool)
    case launchAtLoginUpdated(state: LaunchAtLoginState, errorMessage: String?)

    // Advanced tab
    case openConfigFile
    case openPetsDirectory
    case copyDiagnostics
    case diagnosticsCopied
    case requestUninstallAll(affectedPaths: [String])
    case confirmUninstallAll
    case requestResetAllState
    case confirmResetAllState
    case openConfigFieldDocs
    case cancelConfirmationDialog
    case uninstallAllFinished(errorMessage: String?)
    case resetAllStateFinished(errorMessage: String?)

    case setActionError(String?)
}

public enum SettingsSideEffect: Equatable, Sendable {
    case intent(SettingsIntent)
    case resumeStage
    case focusHost(target: PetTarget, binding: HostBinding?)
    case loadIntegrationPreview(harness: HarnessID, operation: IntegrationOperation)
    case applyIntegrationPlan(plan: IntegrationPlan)
    case saveCustomVoiceURL(URL)
    case savePendingCustomVoiceCommand(command: String, expectedRevision: FileRevision?)
    case confirmPendingTTSCommand(command: String, expectedRevision: FileRevision)
    case removePendingTTSCommand
    case performCopyDiagnostics
    case performUninstallAll
    case performResetAllState
}

// MARK: - Pure Reducer

public enum SettingsReducer {
    /// Builds the dynamic skin picker list without any hardcoded pack count.
    /// Always labels "Auto" with the actual resolved pet name and hides raw sentinel tokens.
    public static func buildSkinOptions(
        for harness: HarnessID,
        selectedPackId: String?,
        autoResolvedPetName: String,
        discoveredPacks: [SettingsSkinDescriptor],
        language: StageLanguage
    ) -> [SkinOptionItem] {
        let normalizedSelected = selectedPackId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAutoSelected = (normalizedSelected == nil || normalizedSelected?.isEmpty == true)
        let isProceduralSelected = (normalizedSelected?.lowercased() == PetResolver.proceduralPackToken)

        var items: [SkinOptionItem] = [
            SkinOptionItem(
                id: "auto",
                kind: .auto(resolvedName: autoResolvedPetName),
                displayName: SettingsStrings.autoSkinLabel(resolvedName: autoResolvedPetName, lang: language),
                badgeText: nil,
                packIdForIntent: nil,
                isSelected: isAutoSelected,
                isResolvedAutoTarget: true
            ),
            SkinOptionItem(
                id: "procedural",
                kind: .procedural,
                displayName: SettingsStrings.builtInPixelLabel(language),
                badgeText: SettingsStrings.preinstalledBadge(language),
                packIdForIntent: PetResolver.proceduralPackToken,
                isSelected: isProceduralSelected,
                isResolvedAutoTarget: false
            )
        ]

        var seenPackIds: Set<String> = []
        for pack in discoveredPacks {
            let lower = pack.id.lowercased()
            guard seenPackIds.insert(lower).inserted else { continue }
            let isSelected = (!isAutoSelected && !isProceduralSelected && normalizedSelected?.lowercased() == lower)
            let kind: SkinOptionItem.Kind
            if let harness = pack.preinstalledHarness {
                kind = .preinstalled(harness: harness)
            } else if let assetId = pack.modelAssetId, !assetId.isEmpty {
                kind = .preinstalledModel(assetId: assetId)
            } else {
                kind = .userPack
            }
            let isBuiltIn: Bool
            switch kind {
            case .preinstalled, .preinstalledModel:
                isBuiltIn = true
            case .userPack, .auto, .procedural:
                isBuiltIn = pack.isPreinstalled
            }
            let badge = isBuiltIn ? SettingsStrings.preinstalledBadge(language) : SettingsStrings.customPackBadge(language)
            items.append(
                SkinOptionItem(
                    id: "pack:\(lower)",
                    kind: kind,
                    displayName: pack.displayName,
                    badgeText: badge,
                    packIdForIntent: pack.id,
                    isSelected: isSelected,
                    isResolvedAutoTarget: false
                )
            )
        }
        return items
    }

    @discardableResult
    public static func reduce(
        state: inout SettingsViewState,
        action: SettingsUIAction
    ) -> [SettingsSideEffect] {
        var effects: [SettingsSideEffect] = []

        switch action {
        case .openWindow(let tab, let focusHarness):
            state.selectedTab = tab
            state.focusedHarness = focusHarness
            state.diagnosticsCopiedFeedback = false

        case .selectTab(let tab):
            state.selectedTab = tab
            state.diagnosticsCopiedFeedback = false

        case .dismissOnboarding:
            state.onboardingDismissed = true

        case .resumeStage:
            effects.append(.resumeStage)

        case let .syncData(
            snapshot,
            config,
            configRevision,
            configError,
            statuses,
            skinInfoByHarness,
            proxyBots,
            ttsCommandTrusted,
            launchAtLoginState,
            nowMs
        ):
            let wasOnboarding = state.firstRunOnboardingNeeded
            state.nowMs = nowMs
            state.language = snapshot?.language ?? config.language
            state.runtimeState = snapshot?.runtimeState ?? (config.paused || !config.enabled ? .paused : .running)
            state.pausedUntilMs = snapshot?.pausedUntilMs ?? config.pauseUntil.map { Int64(($0 * 1000.0).rounded()) }
            state.orcaSplitNamedBots = snapshot?.orcaSplitNamedBots ?? true
            state.availableProxyBots = proxyBots
            state.followHostApps = (config.displayMode == .follow)
            state.askingSoundEnabled = config.askingSoundEnabled
            state.doneSoundEnabled = config.doneSoundEnabled
            state.voiceMode = config.effectiveVoiceMode
            state.ttsCommandTrusted = ttsCommandTrusted
            state.launchAtLoginState = launchAtLoginState
            state.currentConfigRevision = configRevision
            state.currentConfigTTSCommand = config.ttsSpeakCommand
            state.configPathDisplay = snapshot.map { SettingsDiffRedactor.redactPath($0.diagnostics.configPathDisplay) }
                ?? "~/.config/orca-pet-stage/config.json"
            state.petsDirectoryDisplay = SettingsDiffRedactor.redactPath(config.petsDirs.first ?? "~/.config/orca-pet-stage/pets")
            state.configErrorMessage = configError ?? snapshot?.diagnostics.lastConfigError
            state.tokenHealth = snapshot?.diagnostics.tokenHealth ?? .ok

            if let url = config.ttsSpeakUrl {
                state.customVoiceSavedSummary = state.language == .zh ? "已配置本机 HTTP 地址" : "Loopback HTTP endpoint configured"
                if state.customVoiceDraft.isEmpty {
                    state.customVoiceDraft = url
                }
            } else if let cmd = config.ttsSpeakCommand {
                let exec = cmd.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? "command"
                state.customVoiceSavedSummary = ttsCommandTrusted
                    ? (state.language == .zh ? "已信任命令：\(exec)" : "Trusted command: \(exec)")
                    : (state.language == .zh ? "待确认命令：\(exec)" : "Unconfirmed command: \(exec)")
                if state.customVoiceDraft.isEmpty {
                    state.customVoiceDraft = cmd
                }
            } else {
                state.customVoiceSavedSummary = nil
            }

            if let cmd = config.ttsSpeakCommand, !ttsCommandTrusted {
                let validationErr: TTSValidationError?
                if case .failure(let err) = TTSCommandValidator.validateCommand(cmd) {
                    validationErr = err
                } else {
                    validationErr = nil
                }
                let prevError = (state.pendingTTSConfirmation?.command == cmd && state.pendingTTSConfirmation?.displayedRevision == configRevision)
                    ? state.pendingTTSConfirmation?.errorMessage
                    : nil
                state.pendingTTSConfirmation = PendingTTSConfirmation(
                    command: cmd,
                    commandSHA256: StageConfig.commandFingerprint(cmd),
                    displayedRevision: configRevision,
                    configPathDisplay: state.configPathDisplay,
                    validationError: validationErr,
                    selfReportedHashMatched: config.isTTSCommandConfirmed,
                    errorMessage: prevError
                )
            } else {
                state.pendingTTSConfirmation = nil
                if config.ttsSpeakCommand == nil {
                    state.ttsErrorMessage = nil
                }
            }

            state.harnessCards = buildHarnessCards(
                snapshot: snapshot,
                config: config,
                statuses: statuses,
                skinInfoByHarness: skinInfoByHarness,
                language: state.language,
                nowMs: nowMs
            )

            state.orcaCard = buildOrcaCard(
                snapshot: snapshot,
                proxyBots: proxyBots,
                language: state.language,
                nowMs: nowMs
            )
            if state.orcaCard == nil {
                state.orcaExpanded = false
            }

            let verifiedNow = snapshot?.firstRunOnboardingNeeded == false
                || state.harnessCards.contains(where: \.isHandshakeVerified)
                || (state.orcaCard?.connection.isHandshakeVerified == true)
            state.firstRunOnboardingNeeded = !verifiedNow
            if wasOnboarding && verifiedNow {
                state.onboardingCompletedJustNow = true
                state.onboardingDismissed = false
            }

            if let pickerHarness = state.skinPickerHarness,
               let card = state.harnessCards.first(where: { $0.harness == pickerHarness }) {
                let descriptors = state.skinOptions.compactMap { item -> SettingsSkinDescriptor? in
                    switch item.kind {
                    case .auto, .procedural:
                        return nil
                    case .preinstalled(let h):
                        return SettingsSkinDescriptor(
                            id: item.packIdForIntent ?? item.id,
                            displayName: item.displayName,
                            isPreinstalled: true,
                            preinstalledHarness: h,
                            modelAssetId: nil
                        )
                    case .preinstalledModel(let assetId):
                        return SettingsSkinDescriptor(
                            id: item.packIdForIntent ?? item.id,
                            displayName: item.displayName,
                            isPreinstalled: true,
                            preinstalledHarness: nil,
                            modelAssetId: assetId
                        )
                    case .userPack:
                        return SettingsSkinDescriptor(
                            id: item.packIdForIntent ?? item.id,
                            displayName: item.displayName,
                            isPreinstalled: false,
                            preinstalledHarness: nil,
                            modelAssetId: nil
                        )
                    }
                }
                state.skinOptions = buildSkinOptions(
                    for: pickerHarness,
                    selectedPackId: card.selectedPetPackId,
                    autoResolvedPetName: card.autoResolvedPetName,
                    discoveredPacks: descriptors,
                    language: state.language
                )
            }

        case .openSkinPicker(let harness, let options):
            state.skinPickerHarness = harness
            let card = state.harnessCards.first(where: { $0.harness == harness })
            state.skinOptions = buildSkinOptions(
                for: harness,
                selectedPackId: card?.selectedPetPackId,
                autoResolvedPetName: card?.autoResolvedPetName ?? harness.displayName,
                discoveredPacks: options,
                language: state.language
            )

        case .closeSkinPicker:
            state.skinPickerHarness = nil

        case .selectSkin(let harness, let packId):
            state.skinPickerHarness = nil
            effects.append(.intent(.selectSkin(harness: harness, packId: packId)))

        case .setProxyBot(let harness, let botId):
            effects.append(.intent(.setProxyBot(harness: harness, botId: botId)))

        case .setPinnedAlwaysVisible(let harness, let pinned):
            effects.append(.intent(.setPinnedAlwaysVisible(harness: harness, pinned: pinned)))

        case .toggleOrcaExpanded:
            if state.orcaCard != nil {
                state.orcaExpanded.toggle()
            }

        case .setOrcaSplitNamedBots(let split):
            state.orcaSplitNamedBots = split
            effects.append(.intent(.setOrcaSplitNamedBots(split: split)))

        case .jumpToApp(let harness):
            let binding = state.harnessCards.first(where: { $0.harness == harness })?.hostBinding
            effects.append(.focusHost(target: .harness(harness), binding: binding))

        case .requestIntegrationPreview(let harness, let operation):
            effects.append(.loadIntegrationPreview(harness: harness, operation: operation))
            if operation == .install {
                effects.append(.intent(.previewIntegration(harness: harness)))
            }

        case .integrationPreviewLoaded(let plan, let bridgeDetected):
            state.integrationPreview = IntegrationPreviewModalState(
                plan: plan,
                isApplying: false,
                isRechecking: false,
                errorMessage: nil,
                bridgeDetected: bridgeDetected
            )

        case .integrationPreviewFailed(_, let message):
            let redacted = SettingsDiffRedactor.redact(message)
            if let existing = state.integrationPreview {
                state.integrationPreview = IntegrationPreviewModalState(
                    plan: existing.plan,
                    isApplying: false,
                    isRechecking: false,
                    errorMessage: redacted,
                    bridgeDetected: existing.bridgeDetected
                )
            } else {
                state.actionErrorMessage = redacted
            }

        case .recheckIntegrationPreview:
            guard let current = state.integrationPreview else { break }
            state.integrationPreview = IntegrationPreviewModalState(
                plan: current.plan,
                isApplying: false,
                isRechecking: true,
                errorMessage: nil,
                bridgeDetected: current.bridgeDetected
            )
            effects.append(.loadIntegrationPreview(harness: current.plan.harness, operation: current.plan.operation))

        case .cancelIntegrationPreview:
            state.integrationPreview = nil

        case .confirmApplyIntegration:
            guard let current = state.integrationPreview, !current.isApplying, !current.isRechecking else { break }
            guard current.plan.hasFileChanges else {
                state.integrationPreview = nil
                break
            }
            state.integrationPreview = IntegrationPreviewModalState(
                plan: current.plan,
                isApplying: true,
                isRechecking: false,
                errorMessage: nil,
                bridgeDetected: current.bridgeDetected
            )
            effects.append(.applyIntegrationPlan(plan: current.plan))
            if current.plan.operation == .install {
                effects.append(.intent(.applyIntegration(planId: current.plan.planId)))
            } else {
                effects.append(.intent(.uninstallIntegration(harness: current.plan.harness)))
            }

        case .integrationApplyFinished(let result):
            if result.applied {
                state.integrationPreview = nil
                state.actionErrorMessage = nil
            } else {
                let errText = SettingsDiffRedactor.redact(
                    result.errorMessage ?? (state.language == .zh ? "应用失败，请复核后重试。" : "Apply failed. Re-check and retry.")
                )
                if let existing = state.integrationPreview {
                    state.integrationPreview = IntegrationPreviewModalState(
                        plan: existing.plan,
                        isApplying: false,
                        isRechecking: false,
                        errorMessage: errText,
                        bridgeDetected: existing.bridgeDetected
                    )
                } else {
                    state.actionErrorMessage = errText
                }
            }

        case .setFollowHostApps(let follow):
            state.followHostApps = follow
            effects.append(.intent(.setFollowHostApps(follow: follow)))

        case .setAlerts(let asking, let done):
            state.askingSoundEnabled = asking
            state.doneSoundEnabled = done
            effects.append(.intent(.setAlerts(askingSound: asking, doneSound: done)))

        case .setVoiceMode(let mode):
            state.voiceMode = mode
            state.customVoiceValidationError = nil
            switch mode {
            case .off:
                effects.append(.intent(.setVoice(.off)))
            case .system:
                effects.append(.intent(.setVoice(.system)))
            case .custom:
                // Only emit intent once the user saves a validated loopback URL or confirms a command.
                break
            }

        case .updateCustomVoiceDraft(let draft):
            state.customVoiceDraft = draft
            state.customVoiceValidationError = nil

        case .saveCustomVoice:
            switch TTSCommandValidator.classifyCustomInput(state.customVoiceDraft, allowNonLoopback: false) {
            case .failure(let err):
                let msg = err.message(language: state.language)
                state.customVoiceValidationError = msg
                state.ttsErrorMessage = msg
            case .success(.loopbackURL(let url)):
                state.customVoiceValidationError = nil
                state.ttsErrorMessage = nil
                state.voiceMode = .custom
                effects.append(.saveCustomVoiceURL(url))
                effects.append(.intent(.setVoice(.custom(endpointOrCommand: url.absoluteString))))
            case .success(.command(let validated)):
                state.customVoiceValidationError = nil
                state.ttsErrorMessage = nil
                state.voiceMode = .custom
                effects.append(
                    .savePendingCustomVoiceCommand(
                        command: validated.rawTemplate,
                        expectedRevision: state.currentConfigRevision
                    )
                )
            }

        case .confirmPendingTTSCommand:
            guard let pending = state.pendingTTSConfirmation else { break }
            if let validationErr = pending.validationError {
                let msg = validationErr.message(language: state.language)
                state.ttsErrorMessage = msg
                state.pendingTTSConfirmation = PendingTTSConfirmation(
                    command: pending.command,
                    commandSHA256: pending.commandSHA256,
                    displayedRevision: pending.displayedRevision,
                    configPathDisplay: pending.configPathDisplay,
                    validationError: validationErr,
                    selfReportedHashMatched: pending.selfReportedHashMatched,
                    errorMessage: msg
                )
                break
            }
            guard let displayedRev = pending.displayedRevision,
                  let liveRev = state.currentConfigRevision,
                  displayedRev == liveRev,
                  state.currentConfigTTSCommand == pending.command else {
                let msg = state.language == .zh
                    ? "配置文件在展示后已变更，请重新审阅后再确认。"
                    : "Config changed after review. Review the latest file before confirming."
                state.ttsErrorMessage = msg
                state.pendingTTSConfirmation = PendingTTSConfirmation(
                    command: pending.command,
                    commandSHA256: pending.commandSHA256,
                    displayedRevision: state.currentConfigRevision,
                    configPathDisplay: pending.configPathDisplay,
                    validationError: pending.validationError,
                    selfReportedHashMatched: pending.selfReportedHashMatched,
                    errorMessage: msg
                )
                break
            }
            state.ttsErrorMessage = nil
            effects.append(.confirmPendingTTSCommand(command: pending.command, expectedRevision: displayedRev))

        case .removePendingTTSCommand:
            state.pendingTTSConfirmation = nil
            state.ttsErrorMessage = nil
            state.customVoiceValidationError = nil
            effects.append(.removePendingTTSCommand)

        case .setLaunchAtLogin(let enabled):
            guard state.launchAtLoginState.canToggle else {
                state.loginItemErrorMessage = nil
                break
            }
            state.loginItemErrorMessage = nil
            effects.append(.intent(.setLaunchAtLogin(enabled: enabled)))

        case .launchAtLoginUpdated(let loginState, let errorMessage):
            state.launchAtLoginState = loginState
            if loginState == .managedByLaunchAgent {
                state.loginItemErrorMessage = nil
            } else if let errorMessage, !errorMessage.isEmpty {
                state.loginItemErrorMessage = SettingsDiffRedactor.redact(errorMessage)
            } else if loginState == .requiresApproval {
                state.loginItemErrorMessage = SettingsStrings.launchAtLoginNeedsApproval(state.language)
            } else if loginState == .notFound {
                state.loginItemErrorMessage = SettingsStrings.launchAtLoginNotFound(state.language)
            } else {
                state.loginItemErrorMessage = nil
            }

        case .openConfigFile:
            effects.append(.intent(.openConfigFile))

        case .openPetsDirectory:
            effects.append(.intent(.openPetsDirectory))

        case .copyDiagnostics:
            effects.append(.performCopyDiagnostics)
            effects.append(.intent(.copyDiagnostics))

        case .diagnosticsCopied:
            state.diagnosticsCopiedFeedback = true

        case .requestUninstallAll(let affectedPaths):
            state.confirmationDialog = .uninstallAllIntegrations(
                affectedPaths: affectedPaths.map { SettingsDiffRedactor.redactPath($0) }
            )

        case .confirmUninstallAll:
            state.confirmationDialog = nil
            effects.append(.performUninstallAll)
            effects.append(.intent(.uninstallAllIntegrations))

        case .requestResetAllState:
            state.confirmationDialog = .resetAllState

        case .confirmResetAllState:
            state.confirmationDialog = nil
            effects.append(.performResetAllState)
            effects.append(.intent(.resetAllState))

        case .openConfigFieldDocs:
            state.confirmationDialog = .configFieldDocs

        case .cancelConfirmationDialog:
            state.confirmationDialog = nil

        case .uninstallAllFinished(let errorMessage):
            state.actionErrorMessage = errorMessage.map { SettingsDiffRedactor.redact($0) }

        case .resetAllStateFinished(let errorMessage):
            state.actionErrorMessage = errorMessage.map { SettingsDiffRedactor.redact($0) }

        case .setActionError(let msg):
            state.actionErrorMessage = msg.map { SettingsDiffRedactor.redact($0) }
        }

        state.persistentErrors = collectPersistentErrors(state: state)
        return effects
    }

    // MARK: - Helpers

    private static func buildHarnessCards(
        snapshot: Snapshot?,
        config: StageConfig,
        statuses: [HarnessID: HookToolStatus],
        skinInfoByHarness: [HarnessID: SettingsHarnessSkinInfo],
        language: StageLanguage,
        nowMs: Int64
    ) -> [HarnessCardViewState] {
        let pinnedSet = Set(config.pinnedBots)
        let cards = HarnessID.sevenTools.map { harness -> HarnessCardViewState in
            let snap = snapshot?.harnesses.first(where: { $0.harness == harness })
            let st = statuses[harness]
            let skin = skinInfoByHarness[harness]

            let detected = st?.detected ?? snap?.detected ?? false
            let connection: HarnessConnectionSnapshot = {
                if let snapConn = snap?.connection, snapConn.isHandshakeVerified {
                    return snapConn
                }
                if let statusConn = st?.connection {
                    return statusConn
                }
                return snap?.connection ?? HarnessConnectionSnapshot(state: .notConnected)
            }()

            let effectiveBridgeDetected = st?.bridgeDetected
            let configInstalled = st?.configInstalled ?? (connection.state != .notConnected)
            // Only show Codex /hooks trust reminder after hooks have been written and are awaiting handshake.
            let effectiveTrustInstruction: String? = (harness.requiresHookTrustStep && connection.state == .pendingHandshake)
                ? SettingsStrings.codexTrustHint(language)
                : nil
            // Only show DSH concrete bridge guidance when DSH is detected or action is required.
            let dshNeedsAction = (detected || configInstalled || connection.state == .pendingHandshake || connection.state == .error)
            let effectiveBridgeNote: String? = {
                guard harness == .deepseekHarness, dshNeedsAction else { return nil }
                if effectiveBridgeDetected == true {
                    return SettingsStrings.dshBridgeDetectedHint(language)
                }
                return SettingsStrings.dshBridgeMissingHint(language)
            }()

            let statusText = formatConnectionStatus(
                connection: connection,
                detected: detected,
                nowMs: nowMs,
                language: language
            )
            let primaryTitle: String = {
                switch connection.state {
                case .connected where connection.isHandshakeVerified:
                    return SettingsStrings.connected(language)
                case .pendingHandshake:
                    return SettingsStrings.waiting(language)
                case .error:
                    return SettingsStrings.fix(language)
                case .notConnected, .connected:
                    return SettingsStrings.connect(language)
                }
            }()

            let binding = snap?.hostBinding
            let canJump = (binding?.canSafelyFocus == true)
            let canUninstall = configInstalled || (st?.hookEntries ?? 0) > 0 || connection.state == .pendingHandshake || connection.state == .error

            return HarnessCardViewState(
                harness: harness,
                displayName: harness.displayName,
                accentColorHex: skin?.accentColorHex ?? harness.defaultAccentColorHex,
                detected: detected,
                connection: connection,
                urgency: snap?.urgency ?? .idle,
                activeSessionCount: snap?.activeSessionCount ?? 0,
                selectedPetPackId: config.selectedHarnessPet(for: harness) ?? snap?.selectedPetPackId,
                assignedSelectionId: skin?.assignedSelectionId ?? snap?.assignedPetPackId ?? "procedural:\(harness.rawValue)",
                assignedPetPackId: skin?.assignedPackId ?? snap?.assignedPetPackId ?? "procedural:\(harness.rawValue)",
                assignedPetName: skin?.assignedPetName ?? snap?.assignedPetName ?? harness.displayName,
                autoResolvedPetName: skin?.autoResolvedPetName ?? snap?.assignedPetName ?? harness.displayName,
                isProcedural: skin?.isProcedural ?? snap?.isProcedural ?? true,
                proxyBotId: config.proxyBot(for: harness) ?? snap?.proxyBotId,
                pinnedAlwaysVisible: pinnedSet.contains(harness.rawValue) || (snap?.pinnedAlwaysVisible ?? false),
                hostBinding: binding,
                configInstalled: configInstalled,
                needsMigration: st?.needsMigration ?? false,
                hasConflict: st?.hasConflict ?? false,
                bridgeDetected: effectiveBridgeDetected,
                trustInstruction: effectiveTrustInstruction,
                bridgeNote: effectiveBridgeNote,
                statusText: statusText,
                primaryActionTitle: primaryTitle,
                canUninstallHook: canUninstall,
                canJumpToApp: canJump
            )
        }

        // Detected and active tools appear first while preserving canonical order within each tier.
        return cards.sorted { lhs, rhs in
            let lRank = cardSortRank(lhs)
            let rRank = cardSortRank(rhs)
            if lRank != rRank { return lRank < rRank }
            let lIdx = HarnessID.sevenTools.firstIndex(of: lhs.harness) ?? 0
            let rIdx = HarnessID.sevenTools.firstIndex(of: rhs.harness) ?? 0
            return lIdx < rIdx
        }
    }

    private static func cardSortRank(_ card: HarnessCardViewState) -> Int {
        if card.isHandshakeVerified { return 0 }
        if card.connection.state == .pendingHandshake || card.connection.state == .error { return 1 }
        if card.detected { return 2 }
        return 3
    }

    private static func buildOrcaCard(
        snapshot: Snapshot?,
        proxyBots: [ProxyBotOption],
        language: StageLanguage,
        nowMs: Int64
    ) -> OrcaCardViewState? {
        guard let orca = snapshot?.harnesses.first(where: { $0.harness == .orca }) else {
            return nil
        }
        let isPresent = orca.detected
            || !orca.namedBots.isEmpty
            || orca.connection.isHandshakeVerified
            || !proxyBots.isEmpty
        guard isPresent else { return nil }
        return OrcaCardViewState(
            detected: orca.detected,
            connection: orca.connection,
            splitNamedBots: snapshot?.orcaSplitNamedBots ?? true,
            namedBots: orca.namedBots,
            activeSessionCount: orca.activeSessionCount,
            statusText: formatConnectionStatus(
                connection: orca.connection,
                detected: orca.detected,
                nowMs: nowMs,
                language: language
            )
        )
    }

    private static func formatConnectionStatus(
        connection: HarnessConnectionSnapshot,
        detected: Bool,
        nowMs: Int64,
        language: StageLanguage
    ) -> String {
        switch connection.state {
        case .connected where connection.isHandshakeVerified:
            if let rel = SettingsStrings.relativeTime(
                sinceMs: connection.lastEventAtMs ?? connection.lastHandshakeAtMs,
                nowMs: nowMs,
                lang: language
            ) {
                return "\(SettingsStrings.connected(language)) · \(rel)"
            }
            return SettingsStrings.connected(language)
        case .pendingHandshake, .connected:
            return SettingsStrings.waiting(language)
        case .error:
            return SettingsStrings.errorLabel(language)
        case .notConnected:
            return detected ? SettingsStrings.notConnected(language) : SettingsStrings.notDetected(language)
        }
    }

    private static func collectPersistentErrors(state: SettingsViewState) -> [SettingsErrorBanner] {
        var banners: [SettingsErrorBanner] = []
        if let configErr = state.configErrorMessage, !configErr.isEmpty {
            banners.append(
                SettingsErrorBanner(
                    id: "config",
                    source: .config,
                    message: configErr,
                    recoveryAction: .openConfig
                )
            )
        }
        if state.tokenHealth != .ok {
            let msg = state.language == .zh
                ? "本地认证令牌异常（\(state.tokenHealth.rawValue)）。"
                : "Local auth token issue (\(state.tokenHealth.rawValue))."
            banners.append(
                SettingsErrorBanner(
                    id: "token",
                    source: .token,
                    message: msg,
                    recoveryAction: .copyDiagnostics
                )
            )
        }
        for card in state.harnessCards where card.connection.state == .error {
            let detail = card.connection.note ?? card.connection.errorCode ?? SettingsStrings.errorLabel(state.language)
            banners.append(
                SettingsErrorBanner(
                    id: "integration:\(card.harness.rawValue)",
                    source: .integration(card.harness),
                    message: "\(card.displayName): \(detail)",
                    recoveryAction: .recheckIntegration(card.harness)
                )
            )
        }
        if let ttsErr = state.ttsErrorMessage, !ttsErr.isEmpty {
            banners.append(
                SettingsErrorBanner(
                    id: "tts",
                    source: .tts,
                    message: ttsErr,
                    recoveryAction: state.pendingTTSConfirmation != nil ? .reviewPendingTTS : nil
                )
            )
        }
        if let loginErr = state.loginItemErrorMessage, !loginErr.isEmpty {
            banners.append(
                SettingsErrorBanner(
                    id: "launch-at-login",
                    source: .launchAtLogin,
                    message: loginErr,
                    recoveryAction: .retryLoginItem
                )
            )
        }
        if let actionErr = state.actionErrorMessage, !actionErr.isEmpty {
            banners.append(
                SettingsErrorBanner(
                    id: "action",
                    source: .action,
                    message: actionErr,
                    recoveryAction: .copyDiagnostics
                )
            )
        }
        return banners
    }
}
