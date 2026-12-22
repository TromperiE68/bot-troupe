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

// MARK: - Runtime Harness App Icon Catalog (Pure Core, Zero Bundled Third-Party Icons)

public enum HarnessFallbackIcon: String, CaseIterable, Equatable, Sendable {
    case orca
    case codex
    case deepseekHarness
    case antigravity
    case claudeCode
    case cursor
    case geminiCLI
    case openCode
    case external
}

public enum HarnessAppIconResolution: Equatable, Sendable {
    case nativeApp(path: String, bundleId: String?)
    case fallbackSymbol(systemName: String)

    public var isNativeApp: Bool {
        if case .nativeApp = self { return true }
        return false
    }

    public var nativeAppPath: String? {
        if case .nativeApp(let path, _) = self { return path }
        return nil
    }

    public var fallbackSystemName: String {
        switch self {
        case .nativeApp:
            return "app"
        case .fallbackSymbol(let name):
            return name
        }
    }
}

public struct HarnessAppIconSpec: Equatable, Sendable {
    public let bundleIds: [String]
    public let fallbackPaths: [String]
    public let fallbackSystemName: String
    public let fallbackIcon: HarnessFallbackIcon

    public init(
        bundleIds: [String],
        fallbackPaths: [String],
        fallbackSystemName: String,
        fallbackIcon: HarnessFallbackIcon = .external
    ) {
        self.bundleIds = bundleIds
        self.fallbackPaths = fallbackPaths
        self.fallbackSystemName = fallbackSystemName
        self.fallbackIcon = fallbackIcon
    }
}

public protocol HarnessAppLocating: Sendable {
    func applicationURL(forBundleIdentifier bundleId: String) -> URL?
    func fileExists(atPath path: String) -> Bool
}

public enum HarnessAppIconCatalog {
    /// Strict per-harness mapping for runtime lookup of user-installed `.app` icons.
    /// Pure CLI tools (Gemini CLI, OpenCode) intentionally leave `bundleIds` and `fallbackPaths` empty
    /// so unrelated desktop apps (e.g. `/Applications/Gemini.app`) are never misattributed.
    public static func spec(for harness: HarnessID) -> HarnessAppIconSpec {
        switch harness {
        case .orca:
            return HarnessAppIconSpec(
                bundleIds: ["com.stablyai.orca"],
                fallbackPaths: ["/Applications/Orca.app"],
                fallbackSystemName: "point.3.connected.trianglepath.dotted",
                fallbackIcon: .orca
            )
        case .codex:
            // On macOS, OpenAI's desktop app currently carries bundle ID `com.openai.codex`.
            return HarnessAppIconSpec(
                bundleIds: ["com.openai.codex"],
                fallbackPaths: ["/Applications/Codex.app"],
                fallbackSystemName: "terminal",
                fallbackIcon: .codex
            )
        case .deepseekHarness:
            return HarnessAppIconSpec(
                bundleIds: ["com.deepseek.dsh"],
                fallbackPaths: ["/Applications/DeepSeek Harness.app"],
                fallbackSystemName: "terminal",
                fallbackIcon: .deepseekHarness
            )
        case .antigravity:
            return HarnessAppIconSpec(
                bundleIds: ["com.google.antigravity"],
                fallbackPaths: ["/Applications/Antigravity.app"],
                fallbackSystemName: "sparkles",
                fallbackIcon: .antigravity
            )
        case .claudeCode:
            return HarnessAppIconSpec(
                bundleIds: ["com.anthropic.claudefordesktop"],
                fallbackPaths: ["/Applications/Claude.app"],
                fallbackSystemName: "terminal",
                fallbackIcon: .claudeCode
            )
        case .cursor:
            return HarnessAppIconSpec(
                bundleIds: ["com.todesktop.230313mzl4w4u92"],
                fallbackPaths: ["/Applications/Cursor.app"],
                fallbackSystemName: "chevron.left.forwardslash.chevron.right",
                fallbackIcon: .cursor
            )
        case .geminiCLI:
            return HarnessAppIconSpec(
                bundleIds: [],
                fallbackPaths: [],
                fallbackSystemName: "terminal",
                fallbackIcon: .geminiCLI
            )
        case .openCode:
            return HarnessAppIconSpec(
                bundleIds: [],
                fallbackPaths: [],
                fallbackSystemName: "terminal",
                fallbackIcon: .openCode
            )
        case .paseo:
            return HarnessAppIconSpec(
                bundleIds: [],
                fallbackPaths: [],
                fallbackSystemName: "network",
                fallbackIcon: .external
            )
        case .external:
            return HarnessAppIconSpec(
                bundleIds: [],
                fallbackPaths: [],
                fallbackSystemName: "terminal",
                fallbackIcon: .external
            )
        }
    }

    public static func fallbackIcon(for harness: HarnessID) -> HarnessFallbackIcon {
        spec(for: harness).fallbackIcon
    }

    public static func resolve(for harness: HarnessID, locator: HarnessAppLocating) -> HarnessAppIconResolution {
        let entry = spec(for: harness)
        for bundleId in entry.bundleIds {
            if let url = locator.applicationURL(forBundleIdentifier: bundleId) {
                let path = url.standardizedFileURL.path
                if path.lowercased().hasSuffix(".app"), locator.fileExists(atPath: path) {
                    return .nativeApp(path: path, bundleId: bundleId)
                }
            }
        }
        for path in entry.fallbackPaths {
            if path.lowercased().hasSuffix(".app"), locator.fileExists(atPath: path) {
                return .nativeApp(path: path, bundleId: entry.bundleIds.first)
            }
        }
        return .fallbackSymbol(systemName: entry.fallbackSystemName)
    }

    public static func isAppInstalled(for harness: HarnessID, locator: HarnessAppLocating) -> Bool {
        resolve(for: harness, locator: locator).isNativeApp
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
        lang == .zh ? "Stage 设置" : "Stage Settings"
    }

    public static func tabTitle(_ tab: SettingsTab, lang: StageLanguage) -> String {
        switch tab {
        case .pets: return lang == .zh ? "宠物" : "Pets"
        case .behavior: return lang == .zh ? "行为" : "Behavior"
        case .advanced: return lang == .zh ? "高级" : "Advanced"
        }
    }

    public static func onboardingTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "接入一个 AI 工具" : "Connect an AI tool to start"
    }

    public static func onboardingSubtitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "在下方选择工具，点击「接入」。" : "Choose a tool below and click Connect."
    }

    public static func onboardingSkip(_ lang: StageLanguage) -> String {
        lang == .zh ? "暂不" : "Not now"
    }

    public static func onboardingCompleted(_ lang: StageLanguage) -> String {
        lang == .zh ? "已收到首次活动。" : "First activity received."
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

    public static func waitingForActivity(_ lang: StageLanguage) -> String {
        lang == .zh ? "等待首次活动" : "Waiting for first activity"
    }

    public static func waiting(_ lang: StageLanguage) -> String {
        lang == .zh ? "等待活动" : "Waiting"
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

    public static func orcaDetectedNotConnected(_ lang: StageLanguage) -> String {
        lang == .zh ? "已检测到 · 未接入" : "Detected · not connected"
    }

    public static func orcaReceivingEvents(activeCount: Int, lang: StageLanguage) -> String {
        lang == .zh ? "已接入 · \(activeCount) 个活跃会话" : "Active · \(activeCount) session\(activeCount == 1 ? "" : "s")"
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

    public static func skinPickerTitle(targetName: String, lang: StageLanguage) -> String {
        lang == .zh ? "为 \(targetName) 选择形象" : "Choose skin for \(targetName)"
    }

    public static func skinPickerTitle(harnessName: String, lang: StageLanguage) -> String {
        skinPickerTitle(targetName: harnessName, lang: lang)
    }

    public static func skinPickerPreviewHint(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "点选试穿，保存后生效。"
            : "Select to preview. Save to apply."
    }

    public static func skinOptionAccessibilityHint(_ lang: StageLanguage) -> String {
        lang == .zh ? "点选可在桌面短暂试穿" : "Click to briefly preview on desktop"
    }

    public static func skinPickerDraftLabel(name: String, isDirty: Bool, lang: StageLanguage) -> String {
        if isDirty {
            return lang == .zh ? "待保存：\(name)" : "Preview: \(name)"
        }
        return lang == .zh ? "当前：\(name)" : "Current: \(name)"
    }

    public static func saveSkin(_ lang: StageLanguage) -> String {
        lang == .zh ? "保存" : "Save"
    }

    public static func otherToolsSectionTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "其他工具" : "Other Tools"
    }

    public static func orcaBotCount(_ count: Int, lang: StageLanguage) -> String {
        lang == .zh ? "\(count) 个 Bot" : "\(count) bot\(count == 1 ? "" : "s")"
    }

    public static func orcaBotActiveStatus(_ lang: StageLanguage) -> String {
        lang == .zh ? "活跃" : "Active"
    }

    public static func orcaBotAutoSkinLabel(resolvedName: String, lang: StageLanguage) -> String {
        lang == .zh ? "自动 · \(resolvedName)" : "Auto · \(resolvedName)"
    }

    public static func orcaBotMissingPackHint(fallbackName: String, lang: StageLanguage) -> String {
        lang == .zh ? "原形象已移除 · 当前 \(fallbackName)" : "Saved skin missing · using \(fallbackName)"
    }

    /// Strips internal sentinel tokens (such as `__procedural__`) and redundant procedural suffixes
    /// from user-visible skin labels.
    public static func sanitizeSkinDisplayName(_ rawName: String, isProcedural: Bool = false, lang: StageLanguage) -> String {
        if isProcedural {
            return builtInPixelLabel(lang)
        }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if trimmed.isEmpty
            || lower.contains(PetResolver.proceduralPackToken)
            || lower.hasSuffix("(built-in pixel)") {
            return builtInPixelLabel(lang)
        }
        return trimmed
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

    public static func launchAtLoginNotFound(_ lang: StageLanguage, isAppBundle: Bool = false) -> String {
        if isAppBundle {
            return lang == .zh
                ? "系统无法找到当前应用的登录项服务，请将 .app 放到“应用程序”目录后重试。"
                : "macOS could not locate the login item service for this app. Move the .app to Applications and try again."
        }
        return lang == .zh
            ? "当前未从 .app 包启动，无法注册登录项。"
            : "Run from the installed .app bundle to enable."
    }

    public static func launchAtLoginManagedByLaunchAgent(_ lang: StageLanguage) -> String {
        lang == .zh ? "由 LaunchAgent 管理" : "Managed by LaunchAgent"
    }

    public static func stageEffectsLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "舞台特效" : "Stage Effects"
    }

    public static func stageEffectsCaption(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "启用星露谷风格状态气泡、工作道具与协作星光特效（系统减弱动态效果时自动停用）。"
            : "Show Stardew-style state emotes, work props, and collaboration bursts (auto-disabled under Reduce Motion)."
    }

    public static func stageEffectsPausedByOffCaption(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "当前动画活跃度为「关闭（静止）」，特效已暂停；切回低/中/高档后将恢复原开关状态。"
            : "Paused while Animation Activity is Off (Static); restores your toggle when re-enabled."
    }

    public static func animationActivityLabel(_ lang: StageLanguage) -> String {
        lang == .zh ? "动画活跃度" : "Animation Activity"
    }

    public static func animationActivityOption(_ level: AnimationActivityLevel, lang: StageLanguage) -> String {
        switch level {
        case .off:
            return lang == .zh ? "关闭静止" : "Off (Static)"
        case .low:
            return lang == .zh ? "低" : "Low"
        case .medium:
            return lang == .zh ? "中" : "Medium"
        case .high:
            return lang == .zh ? "高" : "High"
        }
    }

    public static func animationActivityCaption(_ level: AnimationActivityLevel, lang: StageLanguage) -> String {
        switch level {
        case .off:
            return lang == .zh
                ? "关闭动画（原地静止）：禁止漫步位移、跳跃与帧动画，并停用全部舞台特效。"
                : "Off (Static): Pets stay still in place with no roaming, hopping, frame animation, or stage effects."
        case .low:
            return lang == .zh
                ? "低活跃度：大幅降低漫步频率与微动幅度，保持极简静谧。"
                : "Low: Very calm strolling intervals and subtle motion cadence."
        case .medium:
            return lang == .zh
                ? "中活跃度（默认）：从容克制的漫步与特效节拍，耐看而不晃眼。"
                : "Medium (Default): Restrained, comfortable strolling and VFX cadence."
        case .high:
            return lang == .zh
                ? "高活跃度：更灵动的漫步频率与完整特效动感。"
                : "High: Lively strolling rhythm and full-tempo VFX energy."
        }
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

    public static func managedPacksSectionTitle(_ lang: StageLanguage) -> String {
        lang == .zh ? "已安装宠物包" : "Installed Pet Packs"
    }

    public static func managedPacksEmpty(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "还没有自己的皮肤包。把素材放进 pets 文件夹后会显示在这里。"
            : "No custom packs yet. Drop a pack into the pets folder to see it here."
    }

    public static func petPackOriginLabel(_ kind: PetPackOriginKind, lang: StageLanguage) -> String {
        switch kind {
        case .managedUserImported:
            return lang == .zh ? "已导入" : "Imported"
        case .externalReadOnly:
            return lang == .zh ? "外部只读" : "External"
        case .preinstalled:
            return lang == .zh ? "预装" : "Built-in"
        case .preinstalledModel:
            return lang == .zh ? "预装模型" : "Built-in model"
        case .procedural:
            return lang == .zh ? "内置像素" : "Built-in pixel"
        }
    }

    public static func deletePetPack(_ lang: StageLanguage) -> String {
        lang == .zh ? "移到废纸篓…" : "Move to Trash…"
    }

    public static func deletePetPackReadOnlyHint(_ lang: StageLanguage) -> String {
        lang == .zh ? "只读皮肤包，Stage 不会改动这里的外部源。" : "Read-only pack. Stage leaves this external source untouched."
    }

    public static func deletePetPackAmbiguousHint(_ lang: StageLanguage) -> String {
        lang == .zh
            ? "有多个皮肤包匹配同一绑定，请先在配置中明确指定。"
            : "Several packs match one binding. Pin it to one pack in config first."
    }

    public static func confirmDeletePetPackTitle(name: String, lang: StageLanguage) -> String {
        lang == .zh ? "将「\(name)」移到废纸篓？" : "Move \"\(name)\" to the Trash?"
    }

    public static func confirmDeletePetPackBody(boundBotNames: [String], lang: StageLanguage) -> String {
        if boundBotNames.isEmpty {
            return lang == .zh
                ? "整个皮肤包目录会移到废纸篓，取消不会改动任何文件。"
                : "The whole pack folder moves to the Trash. Cancel changes nothing."
        }
        if lang == .zh {
            return "整个皮肤包目录会移到废纸篓；\(boundBotNames.joined(separator: "、")) 会回到默认形象。"
        }
        return "The whole pack folder moves to the Trash. \(boundBotNames.joined(separator: ", ")) will revert to the default skin."
    }

    public static func confirmMovePetPackBody(
        name: String,
        directoryName: String,
        bindings: [ManagedPetPackBinding],
        lang: StageLanguage
    ) -> String {
        var lines: [String] = []
        if lang == .zh {
            lines.append("名称：\(name)")
            lines.append("目录：\(directoryName)")
            if bindings.isEmpty {
                lines.append("受影响绑定：无")
            } else {
                lines.append("受影响绑定（删除后恢复默认）：")
                lines.append(contentsOf: bindings.map { "• \($0.displayName) (\($0.rawKey))" })
            }
            lines.append("整个目录会移到废纸篓；取消不会改动文件或配置。")
        } else {
            lines.append("Name: \(name)")
            lines.append("Directory: \(directoryName)")
            if bindings.isEmpty {
                lines.append("Affected bindings: none")
            } else {
                lines.append("Affected bindings (revert to default):")
                lines.append(contentsOf: bindings.map { "• \($0.displayName) (\($0.rawKey))" })
            }
            lines.append("The whole folder moves to the Trash. Cancel changes no files or config.")
        }
        return lines.joined(separator: "\n")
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
        launchAtLoginState: LaunchAtLoginState,
        orcaRosterCount: Int? = nil
    ) -> String {
        var lines: [String] = [
            "orca-pet-stage diagnostics",
            "version: 1.1.0",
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
        let orca = snapshot.harnesses.first(where: { $0.harness == .orca })
        let activeNamedCount = orca?.namedBots.count ?? 0
        let sanitizedRosterCount = orcaRosterCount.map { max(0, $0) }
        let shouldEmitOrcaLine = (orca?.detected == true)
            || activeNamedCount > 0
            || (orca?.connection.isHandshakeVerified == true)
            || ((sanitizedRosterCount ?? 0) > 0)
        if shouldEmitOrcaLine {
            let detected = orca?.detected ?? false
            let connState = orca?.connection.state.rawValue ?? ConnectionState.notConnected.rawValue
            let verified = orca?.connection.isHandshakeVerified ?? false
            var orcaParts: [String] = [
                "  - orca: detected=\(detected)",
                "state=\(connState)",
                "verified=\(verified)",
                "split=\(snapshot.orcaSplitNamedBots)"
            ]
            if let rosterCount = sanitizedRosterCount {
                orcaParts.append("roster_bots=\(rosterCount)")
            }
            orcaParts.append("active_named_bots=\(activeNamedCount)")
            orcaParts.append("named_bots=\(activeNamedCount)")
            lines.append(orcaParts.joined(separator: " "))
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

    /// Single-line contextual hint shown on the main tool card (full notes always remain in the preview sheet).
    public var cardInlineHint: String? {
        switch harness {
        case .codex:
            return trustInstruction
        case .deepseekHarness:
            guard !isHandshakeVerified,
                  bridgeDetected != true,
                  configInstalled || connection.state == .pendingHandshake || connection.state == .error else {
                return nil
            }
            return bridgeNote
        default:
            return nil
        }
    }
}

/// Minimal public roster entry for an Orca named bot (never includes chat content, session IDs, or model/agent config).
public struct OrcaBotRosterItem: Equatable, Identifiable, Sendable {
    public var id: String { entityId }
    public let botId: String
    public let entityId: String
    public let displayName: String
    public let accentColorHex: String
    public let selectedPetPackId: String?
    public let assignedPetPackId: String
    public let assignedSelectionId: String
    public let assignedPetName: String
    public let isProcedural: Bool
    public let isActive: Bool
    public let urgency: UrgencyLevel
    public let activeSessionCount: Int
    public let isSelectedPackMissing: Bool
    public let source: String

    public init(
        botId: String,
        entityId: String? = nil,
        displayName: String,
        accentColorHex: String,
        selectedPetPackId: String? = nil,
        assignedPetPackId: String,
        assignedSelectionId: String? = nil,
        assignedPetName: String,
        isProcedural: Bool,
        isActive: Bool = false,
        urgency: UrgencyLevel = .idle,
        activeSessionCount: Int = 0,
        isSelectedPackMissing: Bool = false,
        source: String = "filesystem"
    ) {
        let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: botId) ?? botId.lowercased()
        self.botId = slug
        self.entityId = entityId ?? "\(HarnessIdNormalizer.orcaEntityPrefix)\(slug)"
        self.displayName = displayName
        self.accentColorHex = accentColorHex
        self.selectedPetPackId = selectedPetPackId
        self.assignedPetPackId = assignedPetPackId
        self.assignedSelectionId = assignedSelectionId ?? assignedPetPackId
        self.assignedPetName = assignedPetName
        self.isProcedural = isProcedural
        self.isActive = isActive
        self.urgency = urgency
        self.activeSessionCount = max(0, activeSessionCount)
        self.isSelectedPackMissing = isSelectedPackMissing
        self.source = source
    }
}

public struct SkinPickerSession: Equatable, Sendable {
    public let target: PetTarget
    public var displayName: String
    /// Persisted selection when the picker opened (used to revert on Cancel).
    public var originalPackId: String?
    /// Currently highlighted / live-previewed draft selection.
    public var draftPackId: String?
    public var autoResolvedPetName: String
    public var isSaving: Bool
    public var errorMessage: String?

    public var harness: HarnessID? {
        if case .harness(let h) = target { return h }
        return nil
    }

    public var orcaBotId: String? {
        if case .orcaBot(let botId) = target { return botId }
        return nil
    }

    public var hasChanged: Bool {
        !SettingsReducer.packTokensEqual(originalPackId, draftPackId)
    }

    public init(
        target: PetTarget,
        displayName: String,
        originalPackId: String?,
        draftPackId: String?,
        autoResolvedPetName: String,
        isSaving: Bool = false,
        errorMessage: String? = nil
    ) {
        self.target = target
        self.displayName = displayName
        self.originalPackId = SettingsReducer.normalizedPackToken(originalPackId)
        self.draftPackId = SettingsReducer.normalizedPackToken(draftPackId)
        self.autoResolvedPetName = autoResolvedPetName
        self.isSaving = isSaving
        self.errorMessage = errorMessage
    }
}

public struct OrcaCardViewState: Equatable, Sendable {
    public let detected: Bool
    public let connection: HarnessConnectionSnapshot
    public let splitNamedBots: Bool
    public let namedBots: [NamedBotSnapshot]
    public let activeSessionCount: Int
    public let statusText: String
    public let roster: [OrcaBotRosterItem]

    public init(
        detected: Bool,
        connection: HarnessConnectionSnapshot,
        splitNamedBots: Bool,
        namedBots: [NamedBotSnapshot],
        activeSessionCount: Int,
        statusText: String,
        roster: [OrcaBotRosterItem] = []
    ) {
        self.detected = detected
        self.connection = connection
        self.splitNamedBots = splitNamedBots
        self.namedBots = namedBots
        self.activeSessionCount = activeSessionCount
        self.statusText = statusText
        self.roster = roster
    }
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
            .init(key: "maxConcurrentPets", typeText: "Int (1–20)", defaultText: "3", description: zh ? "舞台同时显示的桌宠数量上限。" : "Maximum number of concurrently visible pets on stage."),
            .init(key: "keepVisibleWhileWorking", typeText: "Bool", defaultText: "false", description: zh ? "全局出场方式：false 沿用按需显示，true 工作期间持续显示。" : "Global stage visibility while working (false = on-demand, true = keep visible while working)."),
            .init(key: "lingerSeconds", typeText: "Double (0–300)", defaultText: "6.0", description: zh ? "任务结束后停留秒数（0 表示立即退出）。" : "Seconds a pet lingers after a task finishes (0 = exit immediately)."),
            .init(key: "botKeepVisibleWhileWorking", typeText: "Map<String, Bool>", defaultText: "{}", description: zh ? "按 Bot 覆盖出场方式（未设置则继承全局）。" : "Optional per-bot override for keepVisibleWhileWorking (absent = inherit global)."),
            .init(key: "botLingerSeconds", typeText: "Map<String, Double>", defaultText: "{}", description: zh ? "按 Bot 覆盖任务结束后停留秒数（0–300，未设置则继承全局）。" : "Optional per-bot override for lingerSeconds (0–300, absent = inherit global)."),
            .init(key: "bubbleStyle", typeText: "orange (compat)", defaultText: "orange", description: zh ? "兼容旧配置的全局气泡样式键，现统一生效为橙色。" : "Legacy global speech bubble style key; unified to orange."),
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
            .init(key: "pixelParticlesEnabled", typeText: "Bool", defaultText: "true", description: zh ? "启用舞台星露谷风格状态特效与协作粒子（遵循系统减弱动态效果）。" : "Enable Stardew-style stage state effects and collaboration particles (respects Reduce Motion)."),
            .init(key: "animationActivity", typeText: "off | low | medium | high", defaultText: "medium", description: zh ? "控制动画活跃度：off 原地静止无动画无特效，low 极简低频，medium 默认从容克制，high 灵动高频。" : "Animation activity tier: off (static in place, no effects), low (extra calm), medium (default restrained), high (lively)."),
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

public struct ManagedPetPackRow: Equatable, Identifiable, Sendable {
    public let id: String
    public let selectionId: String
    public let displayName: String
    public let directoryName: String
    public let bundlePathDisplay: String
    public let originKind: PetPackOriginKind
    public let isDeletable: Bool
    public let boundBotNames: [String]
    public let stableID: String
    public let managedIdentity: ManagedPetPackIdentity?
    public let bindings: [ManagedPetPackBinding]
    public let hasAmbiguousBindings: Bool
    /// Exact filesystem path (never displayed raw); used only for exact identity lookup/reveal.
    public let bundlePath: String

    public init(
        id: String,
        selectionId: String? = nil,
        displayName: String,
        directoryName: String,
        bundlePathDisplay: String,
        originKind: PetPackOriginKind,
        isDeletable: Bool? = nil,
        boundBotNames: [String] = [],
        stableID: String? = nil,
        managedIdentity: ManagedPetPackIdentity? = nil,
        bindings: [ManagedPetPackBinding] = [],
        hasAmbiguousBindings: Bool = false,
        bundlePath: String = ""
    ) {
        self.id = id
        self.selectionId = selectionId ?? id
        self.displayName = displayName
        self.directoryName = directoryName
        self.bundlePathDisplay = SettingsDiffRedactor.redactPath(bundlePathDisplay)
        self.originKind = originKind
        self.isDeletable = (isDeletable ?? originKind.isDeletable) && originKind.isDeletable
        self.boundBotNames = boundBotNames
        self.managedIdentity = managedIdentity
        self.bindings = bindings
        self.hasAmbiguousBindings = hasAmbiguousBindings
        self.bundlePath = bundlePath
        self.stableID = stableID
            ?? managedIdentity?.stableID
            ?? "\(originKind.rawValue)|\(directoryName.lowercased())|\(bundlePath.isEmpty ? self.bundlePathDisplay : bundlePath)"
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
    public var orcaExpanded: Bool = true
    public var orcaSplitNamedBots: Bool = true
    public var availableProxyBots: [ProxyBotOption] = []

    // Behavior tab
    public var followHostApps: Bool = true
    public var maxVisiblePets: Int = StageConfig.defaultMaxConcurrentPets
    public var keepVisibleWhileWorking: Bool = false
    public var lingerSeconds: Double = StageConfig.defaultLingerSeconds
    public var botKeepVisibleWhileWorkingOverrides: [String: Bool] = [:]
    public var botLingerSecondsOverrides: [String: Double] = [:]
    public var bubbleStyle: BubbleStyle = .orange
    public var askingSoundEnabled: Bool = true
    public var doneSoundEnabled: Bool = false
    public var pixelParticlesEnabled: Bool = true
    public var animationActivity: AnimationActivityLevel = .medium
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
    public var selectedPackID: String?
    public var managedPacksExpanded: Bool = true
    public var managedPetPacks: [ManagedPetPackRow] = []
    public var pendingDeletePack: ManagedPetPackRow? = nil
    public var isDeletingPetPack: Bool = false

    // Transient modals & persistent errors (zero auto-dismiss)
    public var integrationPreview: IntegrationPreviewModalState? = nil
    public var skinPicker: SkinPickerSession? = nil
    public var skinPickerHarness: HarnessID? {
        get { skinPicker?.harness }
        set {
            if newValue == nil {
                skinPicker = nil
            }
        }
    }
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
        guard firstRunOnboardingNeeded, !onboardingDismissed else { return false }
        // Registration precedes the first activity. Detection alone does not imply registration.
        if let orca = orcaCard, orca.activeSessionCount > 0
            || orca.connection.state == .pendingHandshake || orca.connection.state == .connected {
            return false
        }
        return !harnessCards.contains {
            $0.connection.state == .pendingHandshake || $0.connection.state == .connected
        }
    }

    public var connectedCount: Int {
        harnessCards.filter(\.isHandshakeVerified).count + ((orcaCard?.connection.isHandshakeVerified == true) ? 1 : 0)
    }

    public var hasAnyDetectedTool: Bool {
        harnessCards.contains(where: \.detected) || (orcaCard != nil)
    }

    public func botKeepVisibleWhileWorking(_ id: String) -> Bool? {
        guard let canonical = StageConfig.canonicalBehaviorBotKey(for: id) else { return nil }
        if let direct = botKeepVisibleWhileWorkingOverrides[canonical] {
            return direct
        }
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: canonical),
           !HarnessIdNormalizer.isHarnessOrAlias(slug),
           let legacy = botKeepVisibleWhileWorkingOverrides[slug] {
            return legacy
        }
        return nil
    }

    public func botLingerSeconds(_ id: String) -> Double? {
        guard let canonical = StageConfig.canonicalBehaviorBotKey(for: id) else { return nil }
        if let direct = botLingerSecondsOverrides[canonical], direct.isFinite {
            return StageConfig.clampLingerSeconds(direct)
        }
        if let slug = HarnessIdNormalizer.orcaNamedBotSlug(from: canonical),
           !HarnessIdNormalizer.isHarnessOrAlias(slug),
           let legacy = botLingerSecondsOverrides[slug],
           legacy.isFinite {
            return StageConfig.clampLingerSeconds(legacy)
        }
        return nil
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
        nowMs: Int64,
        orcaAppInstalled: Bool? = nil,
        orcaBotRoster: [OrcaBotRosterItem] = [],
        managedPetPacks: [ManagedPetPackRow]? = nil
    )

    // Pets tab
    case openSkinPicker(harness: HarnessID, options: [SettingsSkinDescriptor])
    case openOrcaBotSkinPicker(botId: String, displayName: String, selectedPackId: String?, options: [SkinOptionItem])
    case previewSkinOption(packId: String?)
    case confirmSkinPicker
    case cancelSkinPicker
    case skinSaveSucceeded(target: PetTarget, packId: String?)
    case skinSaveFailed(message: String)
    case closeSkinPicker
    case selectSkin(harness: HarnessID, packId: String?)
    case setProxyBot(harness: HarnessID, botId: String?)
    case setPinnedAlwaysVisible(harness: HarnessID, pinned: Bool)
    case toggleOrcaExpanded
    case selectManagedPack(String)
    case toggleManagedPacksExpanded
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

    // Behavior tab
    case setFollowHostApps(Bool)
    case setAlerts(askingSound: Bool, doneSound: Bool)
    case setPixelParticlesEnabled(Bool)
    case setAnimationActivity(AnimationActivityLevel)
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
    case requestDeletePetPack(stableID: String)
    case confirmDeletePetPack
    case cancelDeletePetPack
    case petPackDeleteFinished(stableID: String, clearedEntityIds: [String] = [], errorMessage: String? = nil)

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
    case setPixelParticlesEnabled(Bool)
    case setAnimationActivity(AnimationActivityLevel)
    case previewSkin(target: PetTarget, packId: String?)
    case cancelSkinPreview(target: PetTarget, restorePackId: String?)
    case commitSkin(target: PetTarget, packId: String?)
}

// MARK: - Pure Reducer

public enum SettingsReducer {
    public static func normalizedPackToken(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func packTokensEqual(_ lhs: String?, _ rhs: String?) -> Bool {
        normalizedPackToken(lhs)?.lowercased() == normalizedPackToken(rhs)?.lowercased()
    }

    /// Builds the dynamic skin picker list without any hardcoded pack count.
    /// Always labels "Auto" with the actual resolved pet name and hides raw sentinel tokens.
    public static func buildSkinOptions(
        for harness: HarnessID,
        selectedPackId: String?,
        autoResolvedPetName: String,
        discoveredPacks: [SettingsSkinDescriptor],
        language: StageLanguage
    ) -> [SkinOptionItem] {
        let normalizedSelected = normalizedPackToken(selectedPackId)
        let isAutoSelected = (normalizedSelected == nil)
        let isProceduralSelected = (normalizedSelected?.lowercased() == PetResolver.proceduralPackToken)
        let safeAutoName = SettingsStrings.sanitizeSkinDisplayName(autoResolvedPetName, lang: language)

        var items: [SkinOptionItem] = [
            SkinOptionItem(
                id: "auto",
                kind: .auto(resolvedName: safeAutoName),
                displayName: SettingsStrings.autoSkinLabel(resolvedName: safeAutoName, lang: language),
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

    /// Builds the dynamic skin picker list for an Orca named bot using the same contract as harness pickers.
    public static func buildOrcaBotSkinOptions(
        selectedPackId: String?,
        autoResolvedPetName: String,
        discoveredPacks: [SettingsSkinDescriptor],
        language: StageLanguage
    ) -> [SkinOptionItem] {
        buildSkinOptions(
            for: .orca,
            selectedPackId: selectedPackId,
            autoResolvedPetName: autoResolvedPetName,
            discoveredPacks: discoveredPacks,
            language: language
        )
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
            nowMs,
            orcaAppInstalled,
            orcaBotRoster,
            managedPetPacks
        ):
            let wasOnboarding = state.firstRunOnboardingNeeded
            state.nowMs = nowMs
            state.language = snapshot?.language ?? config.language
            state.runtimeState = snapshot?.runtimeState ?? (config.paused || !config.enabled ? .paused : .running)
            state.pausedUntilMs = snapshot?.pausedUntilMs ?? config.pauseUntil.map { Int64(($0 * 1000.0).rounded()) }
            state.orcaSplitNamedBots = snapshot?.orcaSplitNamedBots ?? true
            state.availableProxyBots = proxyBots
            state.followHostApps = (config.displayMode == .follow)
            state.maxVisiblePets = StageConfig.clampMaxConcurrentPets(config.maxConcurrentPets)
            state.keepVisibleWhileWorking = config.keepVisibleWhileWorking
            state.lingerSeconds = StageConfig.clampLingerSeconds(config.lingerSeconds)
            state.botKeepVisibleWhileWorkingOverrides = StageConfig.normalizeBotKeepVisibleMap(config.botKeepVisibleWhileWorking)
            state.botLingerSecondsOverrides = StageConfig.normalizeBotLingerMap(config.botLingerSeconds)
            state.bubbleStyle = .orange
            state.askingSoundEnabled = config.askingSoundEnabled
            state.doneSoundEnabled = config.doneSoundEnabled
            state.pixelParticlesEnabled = config.pixelParticlesEnabled
            state.animationActivity = config.animationActivity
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
                orcaBotRoster: orcaBotRoster,
                orcaAppInstalled: orcaAppInstalled,
                language: state.language,
                nowMs: nowMs
            )
            if state.orcaCard == nil {
                state.orcaExpanded = false
            }

            if let managedPetPacks {
                // A stable path can be reused by a replacement pack between scans.
                if let selected = state.selectedPackID {
                    let previous = state.managedPetPacks.first { $0.stableID == selected }
                    let matches = managedPetPacks.filter { $0.stableID == selected }
                    if matches.count != 1 || matches.first?.managedIdentity != previous?.managedIdentity {
                        state.selectedPackID = nil
                    }
                }
                state.managedPetPacks = managedPetPacks
                if let pending = state.pendingDeletePack, !state.isDeletingPetPack,
                   managedPetPacks.filter({ $0.stableID == pending.stableID }) != [pending] {
                    state.pendingDeletePack = nil
                }
            }

            let verifiedNow = snapshot?.firstRunOnboardingNeeded == false
                || state.harnessCards.contains(where: \.isHandshakeVerified)
                || (state.orcaCard?.connection.isHandshakeVerified == true)
            state.firstRunOnboardingNeeded = !verifiedNow
            if wasOnboarding && verifiedNow {
                state.onboardingCompletedJustNow = true
                state.onboardingDismissed = false
            }

            if var session = state.skinPicker {
                let descriptors = extractDescriptors(from: state.skinOptions)
                if !session.hasChanged {
                    switch session.target {
                    case .harness(let h):
                        if let card = state.harnessCards.first(where: { $0.harness == h }) {
                            session.originalPackId = normalizedPackToken(card.selectedPetPackId)
                            session.draftPackId = session.originalPackId
                            session.displayName = card.displayName
                            session.autoResolvedPetName = card.autoResolvedPetName
                        }
                    case .orcaBot(let slug):
                        if let bot = state.orcaCard?.roster.first(where: { $0.botId == slug }) {
                            session.originalPackId = normalizedPackToken(bot.selectedPetPackId)
                            session.draftPackId = session.originalPackId
                            session.displayName = bot.displayName
                        }
                    }
                    state.skinPicker = session
                }
                state.skinOptions = buildSkinOptions(
                    for: session.harness ?? .orca,
                    selectedPackId: session.draftPackId,
                    autoResolvedPetName: session.autoResolvedPetName,
                    discoveredPacks: descriptors,
                    language: state.language
                )
            }

        case .openSkinPicker(let harness, let options):
            let card = state.harnessCards.first(where: { $0.harness == harness })
            let selected = normalizedPackToken(card?.selectedPetPackId)
            let autoName = card?.autoResolvedPetName ?? harness.displayName
            state.skinPicker = SkinPickerSession(
                target: .harness(harness),
                displayName: card?.displayName ?? harness.displayName,
                originalPackId: selected,
                draftPackId: selected,
                autoResolvedPetName: autoName
            )
            state.skinOptions = buildSkinOptions(
                for: harness,
                selectedPackId: selected,
                autoResolvedPetName: autoName,
                discoveredPacks: options,
                language: state.language
            )

        case .openOrcaBotSkinPicker(let botId, let displayName, let selectedPackId, let options):
            let slug = BotIdNormalizer.canonicalOrcaBotSlug(from: botId) ?? botId.lowercased()
            let selected = normalizedPackToken(selectedPackId)
            let autoName: String = options.compactMap { item -> String? in
                if case .auto(let resolvedName) = item.kind { return resolvedName }
                return nil
            }.first ?? SettingsStrings.builtInPixelLabel(state.language)
            state.skinPicker = SkinPickerSession(
                target: .orcaBot(botId: slug),
                displayName: displayName,
                originalPackId: selected,
                draftPackId: selected,
                autoResolvedPetName: SettingsStrings.sanitizeSkinDisplayName(autoName, lang: state.language)
            )
            state.skinOptions = options

        case .previewSkinOption(let packId):
            guard var session = state.skinPicker else { break }
            let normalized = normalizedPackToken(packId)
            session.draftPackId = normalized
            session.errorMessage = nil
            state.skinPicker = session
            let descriptors = extractDescriptors(from: state.skinOptions)
            state.skinOptions = buildSkinOptions(
                for: session.harness ?? .orca,
                selectedPackId: normalized,
                autoResolvedPetName: session.autoResolvedPetName,
                discoveredPacks: descriptors,
                language: state.language
            )
            effects.append(.previewSkin(target: session.target, packId: normalized))

        case .confirmSkinPicker:
            guard var session = state.skinPicker, !session.isSaving else { break }
            if !session.hasChanged {
                state.skinPicker = nil
                effects.append(.cancelSkinPreview(target: session.target, restorePackId: session.originalPackId))
            } else {
                session.isSaving = true
                session.errorMessage = nil
                state.skinPicker = session
                effects.append(.commitSkin(target: session.target, packId: session.draftPackId))
            }

        case .skinSaveSucceeded:
            state.skinPicker = nil
            state.actionErrorMessage = nil

        case .skinSaveFailed(let message):
            let redacted = SettingsDiffRedactor.redact(message)
            if var session = state.skinPicker {
                session.isSaving = false
                session.errorMessage = redacted
                state.skinPicker = session
            }
            state.actionErrorMessage = redacted

        case .cancelSkinPicker, .closeSkinPicker:
            if let session = state.skinPicker {
                state.skinPicker = nil
                effects.append(.cancelSkinPreview(target: session.target, restorePackId: session.originalPackId))
            }

        case .selectSkin(let harness, let packId):
            state.skinPicker = nil
            effects.append(.intent(.selectSkin(harness: harness, packId: packId)))

        case .setProxyBot(let harness, let botId):
            effects.append(.intent(.setProxyBot(harness: harness, botId: botId)))

        case .setPinnedAlwaysVisible(let harness, let pinned):
            effects.append(.intent(.setPinnedAlwaysVisible(harness: harness, pinned: pinned)))

        case .toggleOrcaExpanded:
            if state.orcaCard != nil {
                state.orcaExpanded.toggle()
            }

        case .selectManagedPack(let stableID):
            guard !state.isDeletingPetPack, state.pendingDeletePack == nil,
                  state.managedPetPacks.contains(where: { $0.stableID == stableID }) else { break }
            state.selectedPackID = stableID

        case .toggleManagedPacksExpanded:
            state.managedPacksExpanded.toggle()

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

        case .setPixelParticlesEnabled(let enabled):
            state.pixelParticlesEnabled = enabled
            effects.append(.setPixelParticlesEnabled(enabled))

        case .setAnimationActivity(let level):
            state.animationActivity = level
            effects.append(.setAnimationActivity(level))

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
                let isAppBundle = Bundle.main.bundleURL.pathExtension.lowercased() == "app"
                state.loginItemErrorMessage = SettingsStrings.launchAtLoginNotFound(state.language, isAppBundle: isAppBundle)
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

        case .requestDeletePetPack(let stableID):
            guard !state.isDeletingPetPack else { break }
            let targetKey = stableID
            guard !targetKey.isEmpty,
                  state.managedPetPacks.filter({ $0.stableID == targetKey }).count == 1,
                  let row = state.managedPetPacks.first(where: { $0.stableID == targetKey }) else {
                state.pendingDeletePack = nil
                break
            }
            guard row.isDeletable else {
                state.pendingDeletePack = nil
                state.actionErrorMessage = SettingsStrings.deletePetPackReadOnlyHint(state.language)
                break
            }
            guard !row.hasAmbiguousBindings else {
                state.pendingDeletePack = nil
                state.actionErrorMessage = SettingsStrings.deletePetPackAmbiguousHint(state.language)
                break
            }
            state.selectedPackID = row.stableID
            state.pendingDeletePack = row
            state.actionErrorMessage = nil

        case .confirmDeletePetPack:
            guard let pending = state.pendingDeletePack,
                  !state.isDeletingPetPack,
                  pending.isDeletable,
                  !pending.hasAmbiguousBindings else {
                break
            }
            state.isDeletingPetPack = true
            state.actionErrorMessage = nil

        case .cancelDeletePetPack:
            guard !state.isDeletingPetPack else { break }
            state.pendingDeletePack = nil

        case .petPackDeleteFinished(let stableID, _, let errorMessage):
            state.isDeletingPetPack = false
            state.pendingDeletePack = nil
            if let errorMessage, !errorMessage.isEmpty {
                state.actionErrorMessage = SettingsDiffRedactor.redact(errorMessage)
            } else {
                let targetKey = stableID
                if state.selectedPackID == targetKey { state.selectedPackID = nil }
                state.managedPetPacks.removeAll {
                    $0.stableID == targetKey
                }
                state.actionErrorMessage = nil
            }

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

    private static func extractDescriptors(from options: [SkinOptionItem]) -> [SettingsSkinDescriptor] {
        options.compactMap { item -> SettingsSkinDescriptor? in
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
    }

    private static func buildOrcaCard(
        snapshot: Snapshot?,
        proxyBots: [ProxyBotOption],
        orcaBotRoster: [OrcaBotRosterItem],
        orcaAppInstalled: Bool?,
        language: StageLanguage,
        nowMs: Int64
    ) -> OrcaCardViewState? {
        let orca = snapshot?.harnesses.first(where: { $0.harness == .orca })
        let detected = orcaAppInstalled ?? orca?.detected ?? false
        let connection = orca?.connection ?? HarnessConnectionSnapshot(state: .notConnected)
        let namedBots = orca?.namedBots ?? []
        let activeSessionCount = orca?.activeSessionCount ?? 0

        let isPresent = detected
            || !namedBots.isEmpty
            || connection.isHandshakeVerified
            || activeSessionCount > 0
            || !proxyBots.isEmpty
            || !orcaBotRoster.isEmpty
        guard isPresent else { return nil }

        return OrcaCardViewState(
            detected: detected,
            connection: connection,
            splitNamedBots: snapshot?.orcaSplitNamedBots ?? true,
            namedBots: namedBots,
            activeSessionCount: activeSessionCount,
            statusText: formatOrcaStatus(
                connection: connection,
                detected: detected,
                activeSessionCount: activeSessionCount,
                nowMs: nowMs,
                language: language
            ),
            roster: orcaBotRoster
        )
    }

    private static func formatOrcaStatus(
        connection: HarnessConnectionSnapshot,
        detected: Bool,
        activeSessionCount: Int,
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
            if activeSessionCount > 0 {
                return SettingsStrings.orcaReceivingEvents(activeCount: activeSessionCount, lang: language)
            }
            return SettingsStrings.connected(language)
        case .pendingHandshake, .connected:
            return SettingsStrings.waitingForActivity(language)
        case .error:
            return SettingsStrings.errorLabel(language)
        case .notConnected:
            if activeSessionCount > 0 {
                return SettingsStrings.orcaReceivingEvents(activeCount: activeSessionCount, lang: language)
            }
            return detected ? SettingsStrings.orcaDetectedNotConnected(language) : SettingsStrings.notDetected(language)
        }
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
            return SettingsStrings.waitingForActivity(language)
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
