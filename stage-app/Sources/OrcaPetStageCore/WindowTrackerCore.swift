import CoreGraphics
import Darwin
import Foundation

public struct CGWindowSnapshot: Equatable, Sendable {
    public let ownerName: String
    public let ownerPID: Int32
    public let layer: Int
    public let alpha: Double
    public let cgBounds: CGRect
    public let windowNumber: Int
    public let ownerBundleId: String?

    public init(
        ownerName: String,
        ownerPID: Int32,
        layer: Int,
        alpha: Double,
        cgBounds: CGRect,
        windowNumber: Int = 0,
        ownerBundleId: String? = nil
    ) {
        self.ownerName = ownerName
        self.ownerPID = ownerPID
        self.layer = layer
        self.alpha = alpha
        self.cgBounds = cgBounds
        self.windowNumber = windowNumber
        self.ownerBundleId = ownerBundleId
    }
}

public struct HostAppPreset: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let bundleIds: Set<String>
    public let ownerNames: Set<String>

    public init(id: String, displayName: String, bundleIds: Set<String>, ownerNames: Set<String>) {
        self.id = id
        self.displayName = displayName
        self.bundleIds = Set(bundleIds.map { $0.lowercased() })
        self.ownerNames = Set(ownerNames.map { $0.lowercased() })
    }
}

public struct RunningHostApp: Equatable, Sendable {
    public let pid: Int32
    public let bundleId: String?
    public let appName: String
    public let hostId: String
    public let displayName: String
    public let isHidden: Bool

    public init(
        pid: Int32,
        bundleId: String? = nil,
        appName: String,
        hostId: String,
        displayName: String,
        isHidden: Bool = false
    ) {
        self.pid = pid
        self.bundleId = bundleId
        self.appName = appName
        self.hostId = hostId
        self.displayName = displayName
        self.isHidden = isHidden
    }
}

public struct WindowTrackDecision: Equatable, Sendable {
    public let visible: Bool
    public let orcaFrontmost: Bool
    public let activeHost: String?
    public let activeHostName: String?
    public let activeHostPID: Int32?
    public let orcaAppKitFrame: CGRect?
    public let stageAppKitFrame: CGRect?
    public let reason: String

    public init(
        visible: Bool,
        orcaFrontmost: Bool,
        orcaAppKitFrame: CGRect?,
        stageAppKitFrame: CGRect?,
        reason: String,
        activeHost: String? = nil,
        activeHostName: String? = nil,
        activeHostPID: Int32? = nil
    ) {
        self.visible = visible
        self.orcaFrontmost = orcaFrontmost
        self.activeHost = activeHost ?? (orcaFrontmost ? "orca" : nil)
        self.activeHostName = activeHostName ?? (orcaFrontmost ? "Orca" : nil)
        self.activeHostPID = activeHostPID
        self.orcaAppKitFrame = orcaAppKitFrame
        self.stageAppKitFrame = stageAppKitFrame
        self.reason = reason
    }
}

// MARK: - v0.5.0 Host Verification, Activation & Stage Display Models

public struct HostProcessCandidate: Equatable, Sendable {
    public let pid: Int32
    public let uid: UInt32
    public let bundleId: String?
    public let infoPlistBundleId: String?
    public let appName: String
    public let executablePath: String?
    public let startedAtMs: Int64?
    public let isRegularApp: Bool
    public let isHidden: Bool
    public let isTerminated: Bool

    public init(
        pid: Int32,
        uid: UInt32,
        bundleId: String? = nil,
        infoPlistBundleId: String? = nil,
        appName: String = "",
        executablePath: String? = nil,
        startedAtMs: Int64? = nil,
        isRegularApp: Bool = true,
        isHidden: Bool = false,
        isTerminated: Bool = false
    ) {
        self.pid = pid
        self.uid = uid
        self.bundleId = bundleId
        self.infoPlistBundleId = infoPlistBundleId
        self.appName = appName
        self.executablePath = executablePath
        self.startedAtMs = startedAtMs
        self.isRegularApp = isRegularApp
        self.isHidden = isHidden
        self.isTerminated = isTerminated
    }
}

public enum HostVerificationFailure: String, Codable, Equatable, Hashable, Sendable, Error {
    case unbound = "unbound"
    case invalidBundleId = "invalid_bundle_id"
    case untrustedHost = "untrusted_host"
    case partialPidPairing = "partial_pid_pairing"
    case hostNotRunning = "host_not_running"
    case userMismatch = "user_mismatch"
    case helperOrNonRegularApp = "helper_or_non_regular_app"
    case bundleMismatch = "bundle_mismatch"
    case pidMismatch = "pid_mismatch"
    case pidReuseDetected = "pid_reuse_detected"
    case ambiguousMultipleInstances = "ambiguous_multiple_instances"
    case remoteOrNestedSuppressed = "remote_or_nested_suppressed"
    case activationFailed = "activation_failed"

    /// Lossless projection onto frozen `StageContracts.HostUnavailableReason`.
    public var contractReason: HostUnavailableReason {
        switch self {
        case .unbound, .invalidBundleId, .untrustedHost, .remoteOrNestedSuppressed:
            return .unbound
        case .userMismatch, .helperOrNonRegularApp, .bundleMismatch:
            return .bundleMismatch
        case .pidMismatch, .pidReuseDetected, .partialPidPairing:
            return .pidMismatch
        case .hostNotRunning, .ambiguousMultipleInstances, .activationFailed:
            return .hostNotRunning
        }
    }
}

public struct HostActivationOutcome: Equatable, Sendable {
    public let focused: Bool
    public let bundleId: String?
    public let pid: Int32?
    public let failure: HostVerificationFailure?
    public let candidateCount: Int
    public let contractResult: HostFocusResult
    public let note: String?

    public init(
        focused: Bool,
        bundleId: String? = nil,
        pid: Int32? = nil,
        failure: HostVerificationFailure? = nil,
        candidateCount: Int = 0,
        contractResult: HostFocusResult,
        note: String? = nil
    ) {
        self.focused = focused
        self.bundleId = bundleId
        self.pid = pid
        self.failure = failure
        self.candidateCount = max(0, candidateCount)
        self.contractResult = contractResult
        self.note = note
    }

    public func localizedMessage(language: StageLanguage) -> String? {
        if focused {
            switch language {
            case .zh:
                return "已激活应用（不保证切换至具体标签页）"
            case .en:
                return "Activated host app (exact tab switching is not guaranteed)"
            }
        }
        guard let failure else { return nil }
        switch (language, failure) {
        case (.zh, .unbound), (.zh, .invalidBundleId):
            return WindowTrackerCore.unrecognizedTerminalHint(language: .zh)
        case (.en, .unbound), (.en, .invalidBundleId):
            return WindowTrackerCore.unrecognizedTerminalHint(language: .en)
        case (.zh, .untrustedHost):
            return "宿主应用不在受信白名单"
        case (.en, .untrustedHost):
            return "Host app is not trusted"
        case (.zh, .partialPidPairing):
            return "宿主进程标识不完整"
        case (.en, .partialPidPairing):
            return "Incomplete host process identity"
        case (.zh, .hostNotRunning):
            return "宿主应用未运行"
        case (.en, .hostNotRunning):
            return "Host app is not running"
        case (.zh, .userMismatch):
            return "宿主进程不属于当前用户"
        case (.en, .userMismatch):
            return "Host process belongs to another user"
        case (.zh, .helperOrNonRegularApp):
            return "拒绝激活非主窗口或辅助进程"
        case (.en, .helperOrNonRegularApp):
            return "Refused to activate helper or non-regular app"
        case (.zh, .bundleMismatch):
            return "宿主应用身份不匹配"
        case (.en, .bundleMismatch):
            return "Host app identity mismatch"
        case (.zh, .pidMismatch):
            return "原宿主进程已退出或变更"
        case (.en, .pidMismatch):
            return "Bound host process exited or changed"
        case (.zh, .pidReuseDetected):
            return "检测到 PID 复用，已拒绝跳转"
        case (.en, .pidReuseDetected):
            return "PID reuse detected; focus refused"
        case (.zh, .ambiguousMultipleInstances):
            return "存在多个同名宿主实例，无法唯一确定"
        case (.en, .ambiguousMultipleInstances):
            return "Multiple host instances running; cannot disambiguate"
        case (.zh, .remoteOrNestedSuppressed):
            return "远端或嵌套会话未绑定本机宿主"
        case (.en, .remoteOrNestedSuppressed):
            return "Remote or nested session has no local host binding"
        case (.zh, .activationFailed):
            return "激活宿主应用失败"
        case (.en, .activationFailed):
            return "Failed to activate host app"
        }
    }
}

public protocol HostProcessInspecting: Sendable {
    func currentUserID() -> UInt32
    func runningCandidates() -> [HostProcessCandidate]
    func frontmostCandidate() -> HostProcessCandidate?
}

public protocol HostAppActivating: Sendable {
    /// Activates an already-verified running application process without launching programs or guessing by name.
    func activate(pid: Int32, bundleId: String) -> Bool
}

public struct StageDisplayContext: Equatable, Sendable {
    public let displayMode: DisplayMode
    public let enabled: Bool
    public let frontmost: HostProcessCandidate?
    public let runningCandidates: [HostProcessCandidate]
    public let windows: [CGWindowSnapshot]
    public let ownPID: Int32
    public let currentUID: UInt32
    public let primaryScreenHeight: CGFloat
    public let activeScreenVisibleFrame: CGRect?
    public let isScreenLocked: Bool
    public let isFullscreenOccluded: Bool
    public let customHostApps: [String]
    public let isInteracting: Bool
    public let wasHostFrontmost: Bool
    public let previousActiveHostPID: Int32?
    public let stageHeight: CGFloat
    public let bottomInset: CGFloat
    public let toleranceMs: Int64
    /// Entities configured to stay visible across app switches while actively working/asking.
    public let keepVisibleWhileWorkingEntityIds: Set<String>
    /// Optional unique-Bot visible cap (`nil` = uncapped for legacy callers).
    public let maxVisiblePets: Int?

    public init(
        displayMode: DisplayMode = .follow,
        enabled: Bool = true,
        frontmost: HostProcessCandidate?,
        runningCandidates: [HostProcessCandidate],
        windows: [CGWindowSnapshot] = [],
        ownPID: Int32,
        currentUID: UInt32 = Darwin.getuid(),
        primaryScreenHeight: CGFloat = 900.0,
        activeScreenVisibleFrame: CGRect? = nil,
        isScreenLocked: Bool = false,
        isFullscreenOccluded: Bool = false,
        customHostApps: [String] = [],
        isInteracting: Bool = false,
        wasHostFrontmost: Bool = false,
        previousActiveHostPID: Int32? = nil,
        stageHeight: CGFloat = WindowTrackerCore.defaultStageHeight,
        bottomInset: CGFloat = WindowTrackerCore.defaultBottomInset,
        toleranceMs: Int64 = SessionAggregationPolicy.hostStartTimeToleranceMs,
        keepVisibleWhileWorkingEntityIds: Set<String> = [],
        maxVisiblePets: Int? = nil
    ) {
        self.displayMode = displayMode
        self.enabled = enabled
        self.frontmost = frontmost
        self.runningCandidates = runningCandidates
        self.windows = windows
        self.ownPID = ownPID
        self.currentUID = currentUID
        self.primaryScreenHeight = primaryScreenHeight
        self.activeScreenVisibleFrame = activeScreenVisibleFrame
        self.isScreenLocked = isScreenLocked
        self.isFullscreenOccluded = isFullscreenOccluded
        self.customHostApps = customHostApps
        self.isInteracting = isInteracting
        self.wasHostFrontmost = wasHostFrontmost
        self.previousActiveHostPID = previousActiveHostPID
        self.stageHeight = stageHeight
        self.bottomInset = bottomInset
        self.toleranceMs = toleranceMs
        self.keepVisibleWhileWorkingEntityIds = keepVisibleWhileWorkingEntityIds
        self.maxVisiblePets = maxVisiblePets
    }
}

public struct EntityDisplayState: Equatable, Sendable {
    public let entityId: String
    public let target: PetTarget
    public let harness: HarnessID
    public let urgency: UrgencyLevel
    public let activity: BotActivityKind?
    public let badgeCount: Int
    public let winningSessionKey: SessionKey?
    public let winningHostBinding: HostBinding?
    public let visible: Bool
    public let temporarilyVisibleUnbound: Bool
    public let matchedHostPID: Int32?
    public let matchedHostBundleId: String?
    public let hostHintMessage: String?
    public let reason: String

    public init(
        entityId: String,
        target: PetTarget,
        harness: HarnessID,
        urgency: UrgencyLevel,
        activity: BotActivityKind?,
        badgeCount: Int,
        winningSessionKey: SessionKey?,
        winningHostBinding: HostBinding?,
        visible: Bool,
        temporarilyVisibleUnbound: Bool,
        matchedHostPID: Int32?,
        matchedHostBundleId: String?,
        hostHintMessage: String?,
        reason: String
    ) {
        self.entityId = entityId
        self.target = target
        self.harness = harness
        self.urgency = urgency
        self.activity = activity
        self.badgeCount = badgeCount
        self.winningSessionKey = winningSessionKey
        self.winningHostBinding = winningHostBinding
        self.visible = visible
        self.temporarilyVisibleUnbound = temporarilyVisibleUnbound
        self.matchedHostPID = matchedHostPID
        self.matchedHostBundleId = matchedHostBundleId
        self.hostHintMessage = hostHintMessage
        self.reason = reason
    }
}

public struct StageDisplayDecision: Equatable, Sendable {
    public let visible: Bool
    public let visibleEntityIds: [String]
    public let entities: [EntityDisplayState]
    public let windowDecision: WindowTrackDecision
    public let unrecognizedHostHints: [String: String]
    public let reason: String

    public init(
        visible: Bool,
        visibleEntityIds: [String],
        entities: [EntityDisplayState],
        windowDecision: WindowTrackDecision,
        unrecognizedHostHints: [String: String],
        reason: String
    ) {
        self.visible = visible
        self.visibleEntityIds = visibleEntityIds
        self.entities = entities
        self.windowDecision = windowDecision
        self.unrecognizedHostHints = unrecognizedHostHints
        self.reason = reason
    }
}

/// Cache key binding a resolved `Info.plist` `CFBundleIdentifier` to a specific process lifetime and binary path.
public struct InfoPlistBundleCacheKey: Equatable, Hashable, Sendable {
    public let pid: Int32
    public let startedAtMs: Int64?
    public let executablePath: String

    public init(pid: Int32, startedAtMs: Int64?, executablePath: String) {
        self.pid = pid
        self.startedAtMs = startedAtMs
        self.executablePath = executablePath
    }
}

/// Lightweight value-type cache for `Info.plist` bundle identifiers keyed by PID with lifetime validation.
/// Avoids repeated `open`/`read`/plist parsing on unchanged running processes while invalidating on PID reuse or exec.
public struct InfoPlistBundleCache: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let key: InfoPlistBundleCacheKey
        let bundleId: String?
    }

    private var entries: [Int32: Entry] = [:]
    public private(set) var hits: Int = 0
    public private(set) var misses: Int = 0

    public var count: Int { entries.count }

    public init() {}

    /// Looks up a cached bundle identifier without running any loader.
    /// Returns `.some(value)` on cache hit (where `value` may be `nil` for negative-cached entries) and `.none` on miss.
    public mutating func lookup(for key: InfoPlistBundleCacheKey) -> String?? {
        guard let entry = entries[key.pid], entry.key == key else {
            misses += 1
            return .none
        }
        hits += 1
        return .some(entry.bundleId)
    }

    public mutating func store(bundleId: String?, for key: InfoPlistBundleCacheKey) {
        entries[key.pid] = Entry(key: key, bundleId: bundleId)
    }

    public mutating func bundleId(for key: InfoPlistBundleCacheKey, loader: () -> String?) -> String? {
        if let cached = lookup(for: key) {
            return cached
        }
        let loaded = loader()
        store(bundleId: loaded, for: key)
        return loaded
    }

    public mutating func prune(alivePIDs: Set<Int32>) {
        entries = entries.filter { alivePIDs.contains($0.key) }
    }

    public mutating func invalidate(pid: Int32) {
        entries.removeValue(forKey: pid)
    }

    public mutating func reset() {
        entries.removeAll()
        hits = 0
        misses = 0
    }
}

/// Pure deduplicator comparing `StageDisplayDecision` (with integer-quantized window frames)
/// and quantized `screenFrames` to suppress redundant main-thread callbacks on steady polls.
public struct DisplayDecisionDeduper: Equatable, Sendable {
    private struct QuantizedRect: Equatable, Sendable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        init(_ rect: CGRect) {
            self.x = Int(rect.origin.x.rounded())
            self.y = Int(rect.origin.y.rounded())
            self.width = Int(rect.size.width.rounded())
            self.height = Int(rect.size.height.rounded())
        }

        var cgRect: CGRect {
            CGRect(x: x, y: y, width: width, height: height)
        }
    }

    private var lastDecision: StageDisplayDecision?
    private var lastScreenFrames: [QuantizedRect]?
    private var lastFullscreenDisplayIDs: [UInt32]?

    public init() {}

    /// Returns `true` when `decision`, quantized `screenFrames`, or `fullscreenDisplayIDs`
    /// materially differ from the previous emission, or when `force` is `true`.
    public mutating func shouldEmit(
        decision: StageDisplayDecision,
        screenFrames: [CGRect],
        fullscreenDisplayIDs: Set<CGDirectDisplayID> = [],
        force: Bool = false
    ) -> Bool {
        let normalizedDecision = Self.quantized(decision)
        let quantizedScreens = screenFrames.map(QuantizedRect.init)
        let sortedFullscreenIDs = fullscreenDisplayIDs.map { UInt32($0) }.sorted()
        if !force,
           let prevDecision = lastDecision,
           let prevScreens = lastScreenFrames,
           let prevFullscreen = lastFullscreenDisplayIDs,
           prevDecision == normalizedDecision,
           prevScreens == quantizedScreens,
           prevFullscreen == sortedFullscreenIDs {
            return false
        }
        lastDecision = normalizedDecision
        lastScreenFrames = quantizedScreens
        lastFullscreenDisplayIDs = sortedFullscreenIDs
        return true
    }

    public mutating func reset() {
        lastDecision = nil
        lastScreenFrames = nil
        lastFullscreenDisplayIDs = nil
    }

    private static func quantized(_ decision: StageDisplayDecision) -> StageDisplayDecision {
        let w = decision.windowDecision
        let qOrca = w.orcaAppKitFrame.map { QuantizedRect($0).cgRect }
        let qStage = w.stageAppKitFrame.map { QuantizedRect($0).cgRect }
        let normalizedWindow = WindowTrackDecision(
            visible: w.visible,
            orcaFrontmost: w.orcaFrontmost,
            orcaAppKitFrame: qOrca,
            stageAppKitFrame: qStage,
            reason: w.reason,
            activeHost: w.activeHost,
            activeHostName: w.activeHostName,
            activeHostPID: w.activeHostPID
        )
        return StageDisplayDecision(
            visible: decision.visible,
            visibleEntityIds: decision.visibleEntityIds,
            entities: decision.entities,
            windowDecision: normalizedWindow,
            unrecognizedHostHints: decision.unrecognizedHostHints,
            reason: decision.reason
        )
    }
}

enum HostProcessResolution: Equatable, Sendable {
    case matched(HostProcessCandidate)
    case rejected(failure: HostVerificationFailure, candidateCount: Int)
}

public enum WindowTrackerCore {
    public static let orcaBundleID = "com.stablyai.orca"
    public static let minOrcaWidth: CGFloat = 360.0
    public static let minOrcaHeight: CGFloat = 240.0
    public static let defaultStageHeight: CGFloat = 240.0
    public static let defaultBottomInset: CGFloat = 3.0

    /// Built-in desktop agent and terminal/editor host presets.
    /// Existing GUI presets verified on-host or via vendor documentation:
    /// - Orca: `com.stablyai.orca` (locally verified via Info.plist)
    /// - Codex / unified ChatGPT macOS app: `com.openai.codex` (locally verified via Info.plist)
    /// - Claude Desktop: `com.anthropic.claudefordesktop` (candidate; vendor MDM docs, not installed locally)
    /// - DeepSeek Harness: `com.deepseek.dsh` (locally verified via Info.plist)
    /// - Cursor: `com.todesktop.230313mzl4w4u92` (candidate; vendor bundle ID, not installed locally)
    /// - Antigravity: `com.google.antigravity` (locally verified via Info.plist)
    /// Core terminal & editor presets:
    /// - Terminal: `com.apple.Terminal` (locally verified via Info.plist)
    /// - iTerm2: `com.googlecode.iterm2` (candidate)
    /// - Ghostty: `com.mitchellh.ghostty` (candidate)
    /// - Warp: `dev.warp.Warp-Stable`, `dev.warp.Warp-Preview` (candidate)
    /// - VS Code: `com.microsoft.VSCode`, `com.microsoft.VSCodeInsiders` (candidate)
    public static let defaultHostPresets: [HostAppPreset] = [
        HostAppPreset(
            id: "orca",
            displayName: "Orca",
            bundleIds: ["com.stablyai.orca"],
            ownerNames: ["Orca"]
        ),
        HostAppPreset(
            id: "codex",
            displayName: "Codex",
            bundleIds: ["com.openai.codex"],
            ownerNames: ["Codex"]
        ),
        HostAppPreset(
            id: "claude",
            displayName: "Claude",
            bundleIds: ["com.anthropic.claudefordesktop"],
            ownerNames: ["Claude"]
        ),
        HostAppPreset(
            id: "deepseek-harness",
            displayName: "DeepSeek Harness",
            bundleIds: ["com.deepseek.dsh"],
            ownerNames: ["DeepSeek Harness"]
        ),
        HostAppPreset(
            id: "cursor",
            displayName: "Cursor",
            bundleIds: ["com.todesktop.230313mzl4w4u92"],
            ownerNames: ["Cursor"]
        ),
        HostAppPreset(
            id: "antigravity",
            displayName: "Antigravity",
            bundleIds: ["com.google.antigravity"],
            ownerNames: ["Antigravity"]
        ),
        HostAppPreset(
            id: "terminal",
            displayName: "Terminal",
            bundleIds: ["com.apple.Terminal"],
            ownerNames: ["Terminal"]
        ),
        HostAppPreset(
            id: "iterm2",
            displayName: "iTerm2",
            bundleIds: ["com.googlecode.iterm2"],
            ownerNames: ["iTerm2", "iTerm"]
        ),
        HostAppPreset(
            id: "ghostty",
            displayName: "Ghostty",
            bundleIds: ["com.mitchellh.ghostty"],
            ownerNames: ["Ghostty"]
        ),
        HostAppPreset(
            id: "warp",
            displayName: "Warp",
            bundleIds: ["dev.warp.Warp-Stable", "dev.warp.Warp-Preview"],
            ownerNames: ["Warp"]
        ),
        HostAppPreset(
            id: "vscode",
            displayName: "VS Code",
            bundleIds: ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"],
            ownerNames: ["Code", "Visual Studio Code", "Code - Insiders", "Visual Studio Code - Insiders"]
        )
    ]

    /// Additional candidate terminal/editor bundle IDs aligned with Track 06 (`HookHostMetadataResolver.knownHostBundleIds`).
    /// Not verified locally on this machine; accepted only after strict reverse-DNS and process-identity checks.
    public static let candidateHostBundleIds: Set<String> = Set([
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.exafunction.windsurf",
        "dev.zed.Zed",
        "com.jetbrains.intellij",
        "com.jetbrains.pycharm",
        "com.jetbrains.WebStorm",
        "com.jetbrains.goland",
        "com.jetbrains.CLion",
        "com.jetbrains.RustRover"
    ].map { $0.lowercased() })

    private static let candidateDisplayNamesByLowerBundle: [String: String] = [
        "org.alacritty": "Alacritty",
        "net.kovidgoyal.kitty": "Kitty",
        "com.github.wez.wezterm": "WezTerm",
        "co.zeit.hyper": "Hyper",
        "org.tabby": "Tabby",
        "com.exafunction.windsurf": "Windsurf",
        "dev.zed.zed": "Zed",
        "com.jetbrains.intellij": "IntelliJ IDEA",
        "com.jetbrains.pycharm": "PyCharm",
        "com.jetbrains.webstorm": "WebStorm",
        "com.jetbrains.goland": "GoLand",
        "com.jetbrains.clion": "CLion",
        "com.jetbrains.rustrover": "RustRover"
    ]

    public static let defaultAllowedHostBundleIds: Set<String> = {
        var ids = Set<String>()
        for preset in defaultHostPresets {
            ids.formUnion(preset.bundleIds)
        }
        return ids
    }()

    /// Full trusted host allowlist aligned with Track 06 (`defaultAllowedHostBundleIds` + `candidateHostBundleIds`).
    public static let trustedHostBundleIds: Set<String> = {
        defaultAllowedHostBundleIds.union(candidateHostBundleIds)
    }()

    private static let nestedHelperPathMarkers = [
        "/Contents/Frameworks/",
        "/Contents/PlugIns/",
        "/Contents/XPCServices/",
        "/Contents/Helpers/",
        "/Contents/Library/"
    ]

    /// Strict reverse-DNS bundle identifier validation matching Track 06 (`HookTextSanitizer.validateBundleIdentifier`).
    /// Rejects bare harness slugs (e.g. `codex`, `claude-code`, `orca`), arbitrary app names, paths, and whitespace.
    public static func validateReverseDNSBundleId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Event.isSafeBundleId(trimmed), trimmed.contains(".") else { return nil }
        let segments = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return nil }
        for seg in segments {
            guard !seg.isEmpty else { return nil }
            let valid = seg.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (v >= 0x30 && v <= 0x39)
                    || (v >= 0x41 && v <= 0x5A)
                    || (v >= 0x61 && v <= 0x7A)
                    || v == 0x2D
                    || v == 0x5F
            }
            if !valid { return nil }
        }
        return trimmed
    }

    public static func validatedCustomHostBundleIds(from customHostApps: [String]) -> Set<String> {
        var out = Set<String>()
        for raw in StageConfig.cleanHostAppList(customHostApps) {
            if let valid = validateReverseDNSBundleId(raw) {
                out.insert(valid.lowercased())
            }
        }
        return out
    }

    public static func isTrustedHostBundleId(_ raw: String?, customHostApps: [String] = []) -> Bool {
        guard let valid = validateReverseDNSBundleId(raw) else { return false }
        let lower = valid.lowercased()
        if trustedHostBundleIds.contains(lower) {
            return true
        }
        return validatedCustomHostBundleIds(from: customHostApps).contains(lower)
    }

    public static func presetId(forHostBundleId bundleId: String?) -> String? {
        guard let valid = validateReverseDNSBundleId(bundleId) else { return nil }
        let lower = valid.lowercased()
        for preset in defaultHostPresets where preset.bundleIds.contains(lower) {
            return preset.id
        }
        return BotIdNormalizer.normalize(lower)
    }

    public static func displayName(forHostBundleId bundleId: String?) -> String? {
        guard let valid = validateReverseDNSBundleId(bundleId) else { return nil }
        let lower = valid.lowercased()
        for preset in defaultHostPresets where preset.bundleIds.contains(lower) {
            return preset.displayName
        }
        return candidateDisplayNamesByLowerBundle[lower]
    }

    public static func unrecognizedTerminalHint(language: StageLanguage) -> String {
        switch language {
        case .zh: return "未识别终端"
        case .en: return "Unrecognized terminal"
        }
    }

    /// Returns the enclosing `.app` URL only when `path` directly belongs to a top-level interactive app bundle
    /// (skips nested Electron/macOS helpers under Frameworks/PlugIns/XPCServices/Helpers/Library and `/System/Library/`).
    /// `/System/Applications/` (such as Terminal.app) is allowed.
    public static func topLevelInteractiveAppURL(forExecutablePath path: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        guard !path.split(separator: "/").contains("..") else { return nil }
        let marker = ".app/Contents/MacOS/"
        guard let range = path.range(of: marker) else { return nil }
        if nestedHelperPathMarkers.contains(where: { path.contains($0) }) {
            return nil
        }
        if path.hasPrefix("/System/Library/") {
            return nil
        }
        let appPath = String(path[..<range.lowerBound]) + ".app"
        return URL(fileURLWithPath: appPath, isDirectory: true)
    }

    public static func isTopLevelInteractiveAppPath(_ path: String) -> Bool {
        topLevelInteractiveAppURL(forExecutablePath: path) != nil
    }

    /// Determines whether a non-host foreground window occupies the display in fullscreen mode.
    /// Includes notch (`safeAreaTop`) tolerance on MacBook displays so native fullscreen windows sitting
    /// beneath the camera housing are still recognized while ordinary maximized windows are not misclassified.
    public static func isFullscreenOccluded(
        frontWindowBounds: CGRect?,
        frontBundleId: String?,
        screenFrame: CGRect,
        screenVisibleFrame: CGRect,
        safeAreaTop: CGFloat = 0.0,
        dockHasFullOverlay: Bool = false,
        allowedHostBundleIds: Set<String> = WindowTrackerCore.defaultAllowedHostBundleIds
    ) -> Bool {
        if let bundle = frontBundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !bundle.isEmpty {
            let normalizedAllowed = Set(allowedHostBundleIds.map { $0.lowercased() })
            if normalizedAllowed.contains(bundle) {
                return false
            }
        }

        if dockHasFullOverlay {
            return true
        }

        guard let win = frontWindowBounds,
              screenFrame.width > 0,
              screenFrame.height > 0 else {
            return false
        }

        let tol: CGFloat = 2.0
        let topInset = max(0.0, safeAreaTop)
        let coversWidth = win.width >= (screenFrame.width - tol)
            && abs(win.minX - screenFrame.minX) <= tol
            && abs(win.maxX - screenFrame.maxX) <= tol
        guard coversWidth else { return false }

        // Must reach the bottom screen edge (excludes ordinary maximized windows stopped above a visible Dock).
        let coversBottom = abs(win.minY - screenFrame.minY) <= tol
        guard coversBottom else { return false }

        // Full coverage including menu bar / notch band (e.g. fullscreen video/presentation overlay).
        let coversFullTop = win.maxY >= (screenFrame.maxY - tol)
        if coversFullTop {
            return true
        }

        // Notched display native fullscreen: window fills up to the notch housing (`safeAreaTop`),
        // AND the system menu bar chrome is collapsed (`screenFrame.maxY - screenVisibleFrame.maxY <= tol`).
        let menuBarHidden = (screenFrame.maxY - screenVisibleFrame.maxY) <= tol
        if topInset > 0 && menuBarHidden {
            let coversBelowNotch = win.maxY >= (screenFrame.maxY - topInset - tol)
                && win.height >= (screenFrame.height - topInset - tol)
            if coversBelowNotch {
                return true
            }
        }

        return false
    }

    /// Detects whether a pet dragged near the outer left or right edge of `visibleFrame` should snap into half-body peek.
    /// Edges shared with an adjacent display in `adjacentScreenFrames` (matched against full `currentScreenFrame` when provided,
    /// avoiding Dock-gap false positives) never snap.
    public static func detectEdgePeek(
        petFrame: CGRect,
        visibleFrame: CGRect,
        adjacentScreenFrames: [CGRect] = [],
        currentScreenFrame: CGRect? = nil,
        snapThresholdPt: CGFloat = 18.0
    ) -> PeekEdge {
        let threshold = max(0.0, snapThresholdPt)
        let distLeft = petFrame.minX - visibleFrame.minX
        let distRight = visibleFrame.maxX - petFrame.maxX

        let nearLeft = distLeft <= threshold
        let nearRight = distRight <= threshold
        guard nearLeft || nearRight else { return .none }

        let selfFull = currentScreenFrame ?? visibleFrame

        func isSharedEdge(isLeft: Bool) -> Bool {
            let seamX = isLeft ? selfFull.minX : selfFull.maxX
            for other in adjacentScreenFrames {
                if other.equalTo(selfFull) { continue }
                let otherSeamX = isLeft ? other.maxX : other.minX
                guard abs(otherSeamX - seamX) <= 12.0 else { continue }
                let overlapY = min(other.maxY, petFrame.maxY) - max(other.minY, petFrame.minY)
                if overlapY > 0 {
                    return true
                }
            }
            return false
        }

        let leftCandidate = nearLeft && !isSharedEdge(isLeft: true)
        let rightCandidate = nearRight && !isSharedEdge(isLeft: false)

        if leftCandidate && rightCandidate {
            return distLeft <= distRight ? .left : .right
        }
        if leftCandidate { return .left }
        if rightCandidate { return .right }
        return .none
    }

    public static func matchHostApp(
        bundleId: String?,
        appName: String?,
        hostMode: HostMode = .hosts,
        customHostApps: [String] = []
    ) -> (id: String, displayName: String)? {
        let lowerBundle = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let trimmedName = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerName = trimmedName.lowercased()

        if hostMode == .standalone {
            return nil
        }

        if hostMode == .orca {
            if lowerBundle == orcaBundleID || lowerName == "orca" {
                return ("orca", "Orca")
            }
            return nil
        }

        for preset in defaultHostPresets {
            if !lowerBundle.isEmpty && preset.bundleIds.contains(lowerBundle) {
                return (preset.id, preset.displayName)
            }
        }
        for preset in defaultHostPresets {
            if !lowerName.isEmpty && preset.ownerNames.contains(lowerName) {
                return (preset.id, preset.displayName)
            }
        }

        for rawCustom in StageConfig.cleanHostAppList(customHostApps) {
            let lowerCustom = rawCustom.lowercased()
            if (!lowerBundle.isEmpty && lowerBundle == lowerCustom)
                || (!lowerName.isEmpty && lowerName == lowerCustom) {
                let sanitizedId = BotIdNormalizer.normalize(lowerBundle.isEmpty ? rawCustom : lowerBundle) ?? "custom"
                let display = trimmedName.isEmpty ? rawCustom : trimmedName
                return (sanitizedId, display)
            }
        }

        return nil
    }

    /// Converts CoreGraphics global coordinates (top-left of primary display) to AppKit screen coordinates (bottom-left of primary display).
    public static func convertCGToAppKit(cgRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: cgRect.origin.x,
            y: primaryScreenHeight - (cgRect.origin.y + cgRect.size.height),
            width: cgRect.size.width,
            height: cgRect.size.height
        )
    }

    /// Legacy Orca-only evaluator kept for backwards compatibility with existing callers and tests.
    public static func evaluate(
        windows: [CGWindowSnapshot],
        orcaPID: Int32?,
        frontmostPID: Int32?,
        ownPID: Int32,
        enabled: Bool,
        hasActiveBots: Bool,
        primaryScreenHeight: CGFloat,
        stageHeight: CGFloat = defaultStageHeight,
        bottomInset: CGFloat = defaultBottomInset,
        isInteracting: Bool = false,
        wasOrcaFrontmost: Bool = false
    ) -> WindowTrackDecision {
        var hosts: [RunningHostApp] = []
        if let orcaPID {
            hosts.append(RunningHostApp(
                pid: orcaPID,
                bundleId: orcaBundleID,
                appName: "Orca",
                hostId: "orca",
                displayName: "Orca"
            ))
        }
        return evaluateHost(
            windows: windows,
            hostMode: .orca,
            matchedHosts: hosts,
            customHostApps: [],
            frontmostPID: frontmostPID,
            ownPID: ownPID,
            enabled: enabled,
            hasActiveBots: hasActiveBots,
            primaryScreenHeight: primaryScreenHeight,
            activeScreenVisibleFrame: nil,
            stageHeight: stageHeight,
            bottomInset: bottomInset,
            isInteracting: isInteracting,
            wasHostFrontmost: wasOrcaFrontmost,
            previousActiveHostPID: orcaPID
        )
    }

    public static func evaluateHost(
        windows: [CGWindowSnapshot],
        hostMode: HostMode,
        matchedHosts: [RunningHostApp],
        customHostApps: [String] = [],
        frontmostPID: Int32?,
        ownPID: Int32,
        enabled: Bool,
        hasActiveBots: Bool,
        primaryScreenHeight: CGFloat,
        activeScreenVisibleFrame: CGRect?,
        stageHeight: CGFloat = defaultStageHeight,
        bottomInset: CGFloat = defaultBottomInset,
        isInteracting: Bool = false,
        wasHostFrontmost: Bool = false,
        previousActiveHostPID: Int32? = nil
    ) -> WindowTrackDecision {
        if hostMode == .standalone {
            let safeFrame = activeScreenVisibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let clampedStageHeight = min(stageHeight, max(120.0, safeFrame.height))
            let stageAppKit = CGRect(
                x: safeFrame.minX.rounded(),
                y: (safeFrame.minY + bottomInset).rounded(),
                width: safeFrame.width.rounded(),
                height: clampedStageHeight.rounded()
            )
            if !enabled {
                return WindowTrackDecision(
                    visible: false,
                    orcaFrontmost: false,
                    orcaAppKitFrame: safeFrame,
                    stageAppKitFrame: stageAppKit,
                    reason: "disabled",
                    activeHost: "standalone",
                    activeHostName: "Standalone"
                )
            }
            if !hasActiveBots {
                return WindowTrackDecision(
                    visible: false,
                    orcaFrontmost: false,
                    orcaAppKitFrame: safeFrame,
                    stageAppKitFrame: stageAppKit,
                    reason: "stage_idle",
                    activeHost: "standalone",
                    activeHostName: "Standalone"
                )
            }
            return WindowTrackDecision(
                visible: true,
                orcaFrontmost: false,
                orcaAppKitFrame: safeFrame,
                stageAppKitFrame: stageAppKit,
                reason: "standalone",
                activeHost: "standalone",
                activeHostName: "Standalone"
            )
        }

        // Build lookup of known matched host apps by PID
        var hostsByPID: [Int32: RunningHostApp] = [:]
        for host in matchedHosts {
            hostsByPID[host.pid] = host
        }

        // Resolve effective frontmost PID while guarding against false hides during hover/drag/NSMenu tracking
        let ownAppFrontmost = (frontmostPID != nil && frontmostPID == ownPID)
        let keepPrevious = (ownAppFrontmost && (isInteracting || wasHostFrontmost))
            || (isInteracting && wasHostFrontmost)

        let effectiveFrontPID: Int32? = keepPrevious ? (previousActiveHostPID ?? frontmostPID) : frontmostPID

        // Resolve target host info for the frontmost app
        var targetHost: RunningHostApp? = nil
        if let effectiveFrontPID, let known = hostsByPID[effectiveFrontPID] {
            targetHost = known
        } else if let effectiveFrontPID {
            // Fallback when tests provide windows with ownerBundleId/ownerName without pre-populating matchedHosts
            if let win = windows.first(where: { $0.ownerPID == effectiveFrontPID && $0.layer == 0 }),
               let match = matchHostApp(
                   bundleId: win.ownerBundleId,
                   appName: win.ownerName,
                   hostMode: hostMode,
                   customHostApps: customHostApps
               ) {
                targetHost = RunningHostApp(
                    pid: effectiveFrontPID,
                    bundleId: win.ownerBundleId,
                    appName: win.ownerName,
                    hostId: match.id,
                    displayName: match.displayName
                )
            }
        }

        // In Orca-only mode, preserve legacy fallback when `orcaPID` is nil and only `ownerName == "Orca"` is in `windows`
        if targetHost == nil && hostMode == .orca {
            if let orcaWin = windows.first(where: { $0.layer == 0 && $0.alpha > 0.01 && $0.ownerName == "Orca" }) {
                let isFront = (frontmostPID == orcaWin.ownerPID) || keepPrevious
                if isFront {
                    targetHost = RunningHostApp(
                        pid: orcaWin.ownerPID,
                        bundleId: orcaBundleID,
                        appName: "Orca",
                        hostId: "orca",
                        displayName: "Orca"
                    )
                }
            }
        }

        guard let activeHost = targetHost else {
            // Check if Orca-mode has a visible Orca window so legacy reason strings stay identical
            if hostMode == .orca {
                if let orcaWin = bestWindow(in: windows, matchingHostPID: matchedHosts.first?.pid, fallbackOwnerName: "Orca") {
                    let orcaAppKit = convertCGToAppKit(cgRect: orcaWin.window.cgBounds, primaryScreenHeight: primaryScreenHeight)
                    let clampedStageHeight = min(stageHeight, max(120.0, orcaAppKit.height))
                    let stageAppKit = CGRect(
                        x: orcaAppKit.minX.rounded(),
                        y: (orcaAppKit.minY + bottomInset).rounded(),
                        width: orcaAppKit.width.rounded(),
                        height: clampedStageHeight.rounded()
                    )
                    return WindowTrackDecision(
                        visible: false,
                        orcaFrontmost: false,
                        orcaAppKitFrame: orcaAppKit,
                        stageAppKitFrame: stageAppKit,
                        reason: enabled ? "orca_not_frontmost" : "disabled",
                        activeHost: nil,
                        activeHostName: nil
                    )
                }
                return WindowTrackDecision(
                    visible: false,
                    orcaFrontmost: false,
                    orcaAppKitFrame: nil,
                    stageAppKitFrame: nil,
                    reason: "orca_window_not_visible",
                    activeHost: nil,
                    activeHostName: nil
                )
            }
            return WindowTrackDecision(
                visible: false,
                orcaFrontmost: false,
                orcaAppKitFrame: nil,
                stageAppKitFrame: nil,
                reason: enabled ? "host_not_frontmost" : "disabled",
                activeHost: nil,
                activeHostName: nil
            )
        }

        let isOrca = (activeHost.hostId == "orca")
        let fallbackName: String? = isOrca ? "Orca" : activeHost.appName

        guard !activeHost.isHidden,
              let best = bestWindow(
                  in: windows,
                  matchingHostPID: activeHost.pid,
                  fallbackOwnerName: hostMode == .orca ? "Orca" : fallbackName
              ) else {
            return WindowTrackDecision(
                visible: false,
                orcaFrontmost: isOrca,
                orcaAppKitFrame: nil,
                stageAppKitFrame: nil,
                reason: hostMode == .orca ? "orca_window_not_visible" : "host_window_not_visible",
                activeHost: activeHost.hostId,
                activeHostName: activeHost.displayName,
                activeHostPID: activeHost.pid
            )
        }

        let hostAppKit = convertCGToAppKit(cgRect: best.window.cgBounds, primaryScreenHeight: primaryScreenHeight)
        let clampedStageHeight = min(stageHeight, max(120.0, hostAppKit.height))
        let stageAppKit = CGRect(
            x: hostAppKit.minX.rounded(),
            y: (hostAppKit.minY + bottomInset).rounded(),
            width: hostAppKit.width.rounded(),
            height: clampedStageHeight.rounded()
        )

        if !enabled {
            return WindowTrackDecision(
                visible: false,
                orcaFrontmost: isOrca,
                orcaAppKitFrame: hostAppKit,
                stageAppKitFrame: stageAppKit,
                reason: "disabled",
                activeHost: activeHost.hostId,
                activeHostName: activeHost.displayName,
                activeHostPID: activeHost.pid
            )
        }

        if !hasActiveBots {
            return WindowTrackDecision(
                visible: false,
                orcaFrontmost: isOrca,
                orcaAppKitFrame: hostAppKit,
                stageAppKitFrame: stageAppKit,
                reason: "stage_idle",
                activeHost: activeHost.hostId,
                activeHostName: activeHost.displayName,
                activeHostPID: activeHost.pid
            )
        }

        // Skip occlusion check while actively dragging or showing a pet context menu
        if !isInteracting {
            let bottomStripCG = CGRect(
                x: best.window.cgBounds.minX,
                y: best.window.cgBounds.maxY - min(120.0, best.window.cgBounds.height),
                width: best.window.cgBounds.width,
                height: min(120.0, best.window.cgBounds.height)
            )
            let stripArea = max(1.0, bottomStripCG.width * bottomStripCG.height)

            for idx in 0..<best.index {
                let other = windows[idx]
                guard other.layer == 0, other.alpha > 0.05 else { continue }
                if other.ownerPID == activeHost.pid || other.ownerPID == ownPID { continue }
                let overlap = bottomStripCG.intersection(other.cgBounds)
                if !overlap.isNull && !overlap.isEmpty {
                    let ratio = (overlap.width * overlap.height) / stripArea
                    if ratio >= 0.45 {
                        return WindowTrackDecision(
                            visible: false,
                            orcaFrontmost: isOrca,
                            orcaAppKitFrame: hostAppKit,
                            stageAppKitFrame: stageAppKit,
                            reason: "occluded_by_\(other.ownerName)",
                            activeHost: activeHost.hostId,
                            activeHostName: activeHost.displayName,
                            activeHostPID: activeHost.pid
                        )
                    }
                }
            }
        }

        return WindowTrackDecision(
            visible: true,
            orcaFrontmost: isOrca,
            orcaAppKitFrame: hostAppKit,
            stageAppKitFrame: stageAppKit,
            reason: "ok",
            activeHost: activeHost.hostId,
            activeHostName: activeHost.displayName,
            activeHostPID: activeHost.pid
        )
    }

    // MARK: - v0.5.0 Pure Host Binding Verification, Focus Resolution & Stage Display

    /// Returns true when a non-Orca session declares `parentSessionId` referencing an active Orca session.
    public static func isNestedUnderOrca(
        session: SessionSnapshot,
        activeOrcaSessionIds: Set<String>
    ) -> Bool {
        guard !session.key.harness.isOrca else { return false }
        guard let parent = session.parentSessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parent.isEmpty else {
            return false
        }
        return activeOrcaSessionIds.contains(parent)
    }

    /// Collects active Orca session identifiers across both `orca.sessions` and `orca.namedBots[*].sessions`.
    public static func activeOrcaSessionIds(in snapshot: Snapshot) -> Set<String> {
        var ids = Set<String>()
        for harness in snapshot.harnesses where harness.harness.isOrca {
            for session in harness.sessions where session.urgency.isActive {
                ids.insert(session.key.sessionId)
            }
            for bot in harness.namedBots {
                for session in bot.sessions where session.urgency.isActive {
                    ids.insert(session.key.sessionId)
                }
            }
        }
        return ids
    }

    /// Picks the highest-priority session using `SessionAggregationPolicy.isHigherPriority`.
    /// When `excludingOrcaParents` is non-empty, non-Orca child sessions nested under those Orca IDs are skipped.
    public static func winningSession(
        in sessions: [SessionSnapshot],
        excludingOrcaParents: Set<String> = [],
        activeOnly: Bool = true
    ) -> SessionSnapshot? {
        var best: SessionSnapshot?
        var bestKey: SessionAggregationPolicy.ArbitrationKey?
        for session in sessions {
            if activeOnly && !session.urgency.isActive { continue }
            if !excludingOrcaParents.isEmpty && isNestedUnderOrca(session: session, activeOrcaSessionIds: excludingOrcaParents) {
                continue
            }
            let key = SessionAggregationPolicy.ArbitrationKey(
                urgency: session.urgency,
                occurredAtMs: session.occurredAtMs,
                eventId: session.lastEventId,
                sessionKey: session.key
            )
            if let currentBestKey = bestKey {
                if SessionAggregationPolicy.isHigherPriority(key, than: currentBestKey) {
                    best = session
                    bestKey = key
                }
            } else {
                best = session
                bestKey = key
            }
        }
        return best
    }

    /// Validates a `HostBinding` against strict v0.5.0 security invariants before matching or activating.
    /// Returns `(canonicalBundleId, expectedPid, expectedStartMs)` on success or a specific failure reason.
    static func validateBindingStructure(
        _ binding: HostBinding?,
        customHostApps: [String]
    ) -> Result<(bundleId: String, pid: Int32?, startedAtMs: Int64?), HostVerificationFailure> {
        guard let binding else {
            return .failure(.unbound)
        }
        guard binding.confidence != .unbound else {
            return .failure(.unbound)
        }

        // Strict reverse-DNS bundle ID is required for allowlist verification (never trust bare PID or harness slugs).
        guard let validBundle = validateReverseDNSBundleId(binding.bundleId) else {
            return .failure(.invalidBundleId)
        }
        guard isTrustedHostBundleId(validBundle, customHostApps: customHostApps) else {
            return .failure(.untrustedHost)
        }

        switch binding.confidence {
        case .unbound:
            return .failure(.unbound)
        case .exactPID:
            guard binding.verified else {
                return .failure(.unbound)
            }
            guard let pid = binding.pid, pid > 0,
                  let started = binding.startedAtMs, started > 0 else {
                return .failure(.partialPidPairing)
            }
            return .success((bundleId: validBundle, pid: pid, startedAtMs: started))
        case .bundleOnly:
            guard binding.verified else {
                return .failure(.unbound)
            }
            // Partial PID pairing (e.g. pid without started_at) must never degrade to loose bundle match.
            if binding.pid != nil || binding.startedAtMs != nil {
                return .failure(.partialPidPairing)
            }
            return .success((bundleId: validBundle, pid: nil, startedAtMs: nil))
        case .terminalHint:
            // Environment hints must never smuggle unverified PID or start timestamp pairs.
            if binding.pid != nil || binding.startedAtMs != nil {
                return .failure(.partialPidPairing)
            }
            return .success((bundleId: validBundle, pid: nil, startedAtMs: nil))
        }
    }

    private static func validateCandidateIdentity(
        _ candidate: HostProcessCandidate,
        expectedBundleLower: String,
        currentUID: UInt32
    ) -> HostVerificationFailure? {
        guard candidate.pid > 0, !candidate.isTerminated else {
            return .hostNotRunning
        }
        guard candidate.uid == currentUID else {
            return .userMismatch
        }
        guard let candidateBundle = validateReverseDNSBundleId(candidate.bundleId),
              candidateBundle.lowercased() == expectedBundleLower else {
            return .bundleMismatch
        }
        guard candidate.isRegularApp else {
            return .helperOrNonRegularApp
        }
        guard let execPath = candidate.executablePath,
              isTopLevelInteractiveAppPath(execPath) else {
            return .helperOrNonRegularApp
        }
        guard let plistBundle = validateReverseDNSBundleId(candidate.infoPlistBundleId),
              plistBundle.lowercased() == expectedBundleLower else {
            return .bundleMismatch
        }
        return nil
    }

    private static func startTimesMatch(_ lhs: Int64, _ rhs: Int64, toleranceMs: Int64) -> Bool {
        let diff: UInt64 = lhs >= rhs
            ? UInt64(bitPattern: lhs) &- UInt64(bitPattern: rhs)
            : UInt64(bitPattern: rhs) &- UInt64(bitPattern: lhs)
        return diff <= UInt64(max(0, toleranceMs))
    }

    /// Re-verifies same user, trusted top-level regular app, Info.plist bundle ID, PID, and start time.
    /// Never degrades to loose bundle match on PID reuse/conflict or partial pairing, and rejects ambiguous instances.
    static func resolveVerifiedProcess(
        binding: HostBinding?,
        runningCandidates: [HostProcessCandidate],
        currentUID: UInt32,
        customHostApps: [String] = [],
        toleranceMs: Int64 = SessionAggregationPolicy.hostStartTimeToleranceMs
    ) -> HostProcessResolution {
        let validated: (bundleId: String, pid: Int32?, startedAtMs: Int64?)
        switch validateBindingStructure(binding, customHostApps: customHostApps) {
        case .success(let value):
            validated = value
        case .failure(let failure):
            return .rejected(failure: failure, candidateCount: 0)
        }

        let expectedBundleLower = validated.bundleId.lowercased()
        let liveCandidates = runningCandidates.filter { $0.pid > 0 && !$0.isTerminated }

        // Exact PID + start timestamp mode
        if let expectedPid = validated.pid, let expectedStartMs = validated.startedAtMs {
            let pidMatches = liveCandidates.filter { $0.pid == expectedPid }
            if pidMatches.count > 1 {
                return .rejected(failure: .ambiguousMultipleInstances, candidateCount: pidMatches.count)
            }
            if let candidate = pidMatches.first {
                if let identityError = validateCandidateIdentity(
                    candidate,
                    expectedBundleLower: expectedBundleLower,
                    currentUID: currentUID
                ) {
                    return .rejected(failure: identityError, candidateCount: 1)
                }
                guard let candidateStart = candidate.startedAtMs,
                      startTimesMatch(candidateStart, expectedStartMs, toleranceMs: toleranceMs) else {
                    return .rejected(failure: .pidReuseDetected, candidateCount: 1)
                }
                return .matched(candidate)
            }
            // Exact PID exited: never degrade to another running instance sharing the same bundle ID.
            let sameBundleCount = liveCandidates.filter {
                $0.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == expectedBundleLower
            }.count
            if sameBundleCount > 0 {
                return .rejected(failure: .pidMismatch, candidateCount: sameBundleCount)
            }
            return .rejected(failure: .hostNotRunning, candidateCount: 0)
        }

        // Bundle-only / terminal-hint mode (no PID): require a unique trusted same-user regular instance.
        let matchingBundleCandidates = liveCandidates.filter {
            $0.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == expectedBundleLower
        }
        if matchingBundleCandidates.isEmpty {
            return .rejected(failure: .hostNotRunning, candidateCount: 0)
        }

        var trustedMatches: [HostProcessCandidate] = []
        var firstRejection: HostVerificationFailure?
        for candidate in matchingBundleCandidates {
            if let err = validateCandidateIdentity(
                candidate,
                expectedBundleLower: expectedBundleLower,
                currentUID: currentUID
            ) {
                if firstRejection == nil {
                    firstRejection = err
                }
            } else {
                trustedMatches.append(candidate)
            }
        }

        if trustedMatches.isEmpty {
            return .rejected(
                failure: firstRejection ?? .bundleMismatch,
                candidateCount: matchingBundleCandidates.count
            )
        }
        // Suspicious conflict: another user's regular app claims the exact same bundle ID.
        let hasOtherUserRegularConflict = matchingBundleCandidates.contains {
            $0.uid != currentUID && $0.isRegularApp
        }
        if hasOtherUserRegularConflict {
            return .rejected(failure: .userMismatch, candidateCount: matchingBundleCandidates.count)
        }
        if trustedMatches.count > 1 {
            return .rejected(failure: .ambiguousMultipleInstances, candidateCount: trustedMatches.count)
        }
        return .matched(trustedMatches[0])
    }

    private static let noTabGuaranteeNote = "Exact terminal tab or pane switching is not guaranteed."

    /// Verifies `binding` live against `inspector` and activates the unique trusted running app via `activator`.
    /// Never falls back to Orca, never matches arbitrary names, never launches programs.
    public static func focusHost(
        binding: HostBinding?,
        customHostApps: [String] = [],
        inspector: HostProcessInspecting,
        activator: HostAppActivating,
        toleranceMs: Int64 = SessionAggregationPolicy.hostStartTimeToleranceMs
    ) -> HostActivationOutcome {
        let resolution = resolveVerifiedProcess(
            binding: binding,
            runningCandidates: inspector.runningCandidates(),
            currentUID: inspector.currentUserID(),
            customHostApps: customHostApps,
            toleranceMs: toleranceMs
        )
        switch resolution {
        case .rejected(let failure, let count):
            return HostActivationOutcome(
                focused: false,
                bundleId: nil,
                pid: nil,
                failure: failure,
                candidateCount: count,
                contractResult: .unavailable(reason: failure.contractReason)
            )
        case .matched(let candidate):
            let canonicalBundle = validateReverseDNSBundleId(candidate.infoPlistBundleId)
                ?? validateReverseDNSBundleId(candidate.bundleId)
                ?? ""
            guard !canonicalBundle.isEmpty else {
                return HostActivationOutcome(
                    focused: false,
                    bundleId: nil,
                    pid: nil,
                    failure: .bundleMismatch,
                    candidateCount: 1,
                    contractResult: .unavailable(reason: .bundleMismatch)
                )
            }
            guard activator.activate(pid: candidate.pid, bundleId: canonicalBundle) else {
                return HostActivationOutcome(
                    focused: false,
                    bundleId: canonicalBundle,
                    pid: candidate.pid,
                    failure: .activationFailed,
                    candidateCount: 1,
                    contractResult: .unavailable(reason: .hostNotRunning)
                )
            }
            return HostActivationOutcome(
                focused: true,
                bundleId: canonicalBundle,
                pid: candidate.pid,
                failure: nil,
                candidateCount: 1,
                contractResult: .focused(bundleId: canonicalBundle, pid: candidate.pid),
                note: noTabGuaranteeNote
            )
        }
    }

    /// Double-click helper: resolves `target` inside `snapshot`, picks its globally winning session,
    /// and strictly verifies/activates that winner's `HostBinding` (never borrowing a losing session's host or Orca).
    public static func focusTarget(
        target: PetTarget,
        snapshot: Snapshot,
        customHostApps: [String] = [],
        inspector: HostProcessInspecting,
        activator: HostAppActivating,
        toleranceMs: Int64 = SessionAggregationPolicy.hostStartTimeToleranceMs
    ) -> HostActivationOutcome {
        let orcaParents = activeOrcaSessionIds(in: snapshot)
        let binding = winningHostBinding(for: target, in: snapshot, activeOrcaSessionIds: orcaParents)
        return focusHost(
            binding: binding,
            customHostApps: customHostApps,
            inspector: inspector,
            activator: activator,
            toleranceMs: toleranceMs
        )
    }

    /// Menu helper: looks up the exact `SessionKey` inside `snapshot` and strictly verifies/activates its `HostBinding`.
    public static func focusSession(
        key: SessionKey,
        snapshot: Snapshot,
        customHostApps: [String] = [],
        inspector: HostProcessInspecting,
        activator: HostAppActivating,
        toleranceMs: Int64 = SessionAggregationPolicy.hostStartTimeToleranceMs
    ) -> HostActivationOutcome {
        guard let found = findSession(key: key, in: snapshot) else {
            return HostActivationOutcome(
                focused: false,
                bundleId: nil,
                pid: nil,
                failure: .unbound,
                candidateCount: 0,
                contractResult: .unavailable(reason: .unbound)
            )
        }
        let orcaParents = activeOrcaSessionIds(in: snapshot)
        if isNestedUnderOrca(session: found.session, activeOrcaSessionIds: orcaParents) {
            return HostActivationOutcome(
                focused: false,
                bundleId: nil,
                pid: nil,
                failure: .remoteOrNestedSuppressed,
                candidateCount: 0,
                contractResult: .unavailable(reason: .unbound)
            )
        }
        let binding = resolvedSessionBinding(
            session: found.session,
            parentOrcaBinding: found.parentOrcaBinding
        )
        return focusHost(
            binding: binding,
            customHostApps: customHostApps,
            inspector: inspector,
            activator: activator,
            toleranceMs: toleranceMs
        )
    }

    private static func resolvedSessionBinding(
        session: SessionSnapshot,
        parentOrcaBinding: HostBinding?
    ) -> HostBinding? {
        if let explicit = session.hostBinding {
            return explicit
        }
        // Only Orca-owned sessions without an explicit binding may inherit a verified com.stablyai.orca parent binding.
        if session.key.harness.isOrca,
           let parentOrcaBinding,
           parentOrcaBinding.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == orcaBundleID,
           parentOrcaBinding.confidence != .unbound {
            return parentOrcaBinding
        }
        return nil
    }

    private static func deduplicatedSessions(
        primary: [SessionSnapshot],
        secondary: [SessionSnapshot]
    ) -> [SessionSnapshot] {
        var seen = Set<String>()
        var result: [SessionSnapshot] = []
        for s in primary + secondary {
            if seen.insert(s.key.canonicalKey).inserted {
                result.append(s)
            }
        }
        return result
    }

    private static func findSession(
        key: SessionKey,
        in snapshot: Snapshot
    ) -> (session: SessionSnapshot, parentOrcaBinding: HostBinding?)? {
        for harness in snapshot.harnesses {
            let parentOrca = harness.harness.isOrca ? harness.hostBinding : nil
            if let direct = harness.sessions.first(where: { $0.key.canonicalKey == key.canonicalKey }) {
                return (direct, parentOrca)
            }
            if harness.harness.isOrca {
                for bot in harness.namedBots {
                    if let nested = bot.sessions.first(where: { $0.key.canonicalKey == key.canonicalKey }) {
                        return (nested, parentOrca)
                    }
                }
            }
        }
        return nil
    }

    private static func winningHostBinding(
        for target: PetTarget,
        in snapshot: Snapshot,
        activeOrcaSessionIds: Set<String>
    ) -> HostBinding? {
        switch target {
        case .harness(let harnessId):
            guard let harness = snapshot.harnesses.first(where: { $0.harness == harnessId }) else {
                return nil
            }
            let allSessions: [SessionSnapshot]
            if harness.harness.isOrca {
                let botSessions = harness.namedBots.flatMap { $0.sessions }
                allSessions = deduplicatedSessions(primary: harness.sessions, secondary: botSessions)
            } else {
                allSessions = harness.sessions
            }
            if !allSessions.isEmpty {
                guard let winner = winningSession(
                    in: allSessions,
                    excludingOrcaParents: activeOrcaSessionIds,
                    activeOnly: true
                ) ?? winningSession(
                    in: allSessions,
                    excludingOrcaParents: activeOrcaSessionIds,
                    activeOnly: false
                ) else {
                    return nil
                }
                return resolvedSessionBinding(
                    session: winner,
                    parentOrcaBinding: harness.harness.isOrca ? harness.hostBinding : nil
                )
            }
            return harness.hostBinding

        case .orcaBot(let rawBotId):
            let normalizedId = BotIdNormalizer.normalize(rawBotId) ?? rawBotId.lowercased()
            guard let orca = snapshot.harnesses.first(where: { $0.harness.isOrca }),
                  let bot = orca.namedBots.first(where: { $0.botId == normalizedId }) else {
                return nil
            }
            if !bot.sessions.isEmpty {
                guard let winner = winningSession(in: bot.sessions, activeOnly: true)
                    ?? winningSession(in: bot.sessions, activeOnly: false) else {
                    return nil
                }
                return resolvedSessionBinding(session: winner, parentOrcaBinding: orca.hostBinding)
            }
            // No sessions populated: inherit parent Orca binding only when it is explicitly Orca.
            if let parent = orca.hostBinding,
               parent.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == orcaBundleID,
               parent.confidence != .unbound {
                return parent
            }
            return nil
        }
    }

    private struct DisplayEntitySpec {
        let entityId: String
        let target: PetTarget
        let harness: HarnessID
        let urgency: UrgencyLevel
        let activity: BotActivityKind?
        let badgeCount: Int
        let sessions: [SessionSnapshot]
        let fallbackBinding: HostBinding?
        let parentOrcaBinding: HostBinding?
        let hidden: Bool
        let pinned: Bool
        let nestedAllSuppressed: Bool
    }

    /// Pure v0.5.0 stage display evaluator driven by `Snapshot` and `HostBinding`.
    /// - Default `follow`: shows an entity when any valid associated host is frontmost (or temporarily when active with no reliable binding, returning a concise unrecognized-terminal hint); tracks the frontmost host window while preserving global arbitration on each entity.
    /// - `desktop`: shows active or pinned non-hidden entities across apps.
    /// - Both modes enforce `enabled`, `runtimeState`, screen-lock, and fullscreen suppression.
    public static func evaluateDisplay(
        snapshot: Snapshot,
        context: StageDisplayContext
    ) -> StageDisplayDecision {
        let safeFallbackFrame = context.activeScreenVisibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let fallbackStageFrame = makeStageFrame(
            fromAppKitHostFrame: safeFallbackFrame,
            stageHeight: context.stageHeight,
            bottomInset: context.bottomInset
        )
        let activeOrcaIds = activeOrcaSessionIds(in: snapshot)
        let hintText = unrecognizedTerminalHint(language: snapshot.language)
        let liveInteractions = snapshot.activeInteractions.filter { $0.expiresAtMs > snapshot.generatedAtMs }

        // Expand Snapshot into display entities (Orca split vs merged stays strictly inside Orca).
        var specs: [DisplayEntitySpec] = []
        for harness in snapshot.harnesses {
            if harness.harness.isOrca && snapshot.orcaSplitNamedBots && !harness.namedBots.isEmpty {
                for bot in harness.namedBots {
                    specs.append(DisplayEntitySpec(
                        entityId: "orca:\(bot.botId)",
                        target: .orcaBot(botId: bot.botId),
                        harness: .orca,
                        urgency: bot.urgency,
                        activity: bot.activity,
                        badgeCount: bot.badgeCount,
                        sessions: bot.sessions,
                        fallbackBinding: bot.sessions.isEmpty ? harness.hostBinding : nil,
                        parentOrcaBinding: harness.hostBinding,
                        hidden: bot.hidden,
                        pinned: harness.pinnedAlwaysVisible,
                        nestedAllSuppressed: false
                    ))
                }
            } else {
                let rawSessions = harness.harness.isOrca
                    ? deduplicatedSessions(primary: harness.sessions, secondary: harness.namedBots.flatMap { $0.sessions })
                    : harness.sessions
                let nonNested = rawSessions.filter {
                    !isNestedUnderOrca(session: $0, activeOrcaSessionIds: activeOrcaIds)
                }
                let nestedAllSuppressed = !harness.harness.isOrca
                    && !rawSessions.isEmpty
                    && nonNested.isEmpty
                specs.append(DisplayEntitySpec(
                    entityId: harness.harness.rawValue,
                    target: .harness(harness.harness),
                    harness: harness.harness,
                    urgency: harness.urgency,
                    activity: harness.activity,
                    badgeCount: harness.badgeCount,
                    sessions: nonNested,
                    fallbackBinding: nonNested.isEmpty ? (nestedAllSuppressed ? nil : harness.hostBinding) : nil,
                    parentOrcaBinding: harness.harness.isOrca ? harness.hostBinding : nil,
                    hidden: harness.hidden,
                    pinned: harness.pinnedAlwaysVisible,
                    nestedAllSuppressed: nestedAllSuppressed
                ))
            }
        }

        let specEntityIds = Set(specs.map(\.entityId))
        var interactionParticipantIds = Set<String>()
        func resolveParticipantId(_ raw: String) -> String? {
            guard let norm = StageStateMachine.normalizeEntityId(raw) else { return nil }
            if specEntityIds.contains(norm) { return norm }
            if snapshot.orcaSplitNamedBots {
                let prefixed = "\(HarnessIdNormalizer.orcaEntityPrefix)\(norm)"
                if specEntityIds.contains(prefixed) { return prefixed }
            } else if !HarnessIdNormalizer.isHarnessOrAlias(norm), specEntityIds.contains(HarnessID.orca.rawValue) {
                return HarnessID.orca.rawValue
            }
            if HarnessIdNormalizer.orcaNamedBotSlug(from: norm) != nil, specEntityIds.contains(HarnessID.orca.rawValue) {
                return HarnessID.orca.rawValue
            }
            return nil
        }
        for ix in liveInteractions {
            if let fromId = resolveParticipantId(ix.fromBot),
               let toId = resolveParticipantId(ix.toBot),
               fromId != toId {
                interactionParticipantIds.insert(fromId)
                interactionParticipantIds.insert(toId)
            }
        }

        func makeSuppressedResult(reason: String) -> StageDisplayDecision {
            let entities = specs.map { spec -> EntityDisplayState in
                let winner = winningSession(in: spec.sessions, activeOnly: true)
                    ?? winningSession(in: spec.sessions, activeOnly: false)
                let winnerBinding = winner.map {
                    resolvedSessionBinding(session: $0, parentOrcaBinding: spec.parentOrcaBinding)
                } ?? spec.fallbackBinding
                return EntityDisplayState(
                    entityId: spec.entityId,
                    target: spec.target,
                    harness: spec.harness,
                    urgency: spec.urgency,
                    activity: spec.activity,
                    badgeCount: spec.badgeCount,
                    winningSessionKey: winner?.key,
                    winningHostBinding: winnerBinding,
                    visible: false,
                    temporarilyVisibleUnbound: false,
                    matchedHostPID: nil,
                    matchedHostBundleId: nil,
                    hostHintMessage: nil,
                    reason: spec.hidden ? "hidden" : reason
                )
            }
            return StageDisplayDecision(
                visible: false,
                visibleEntityIds: [],
                entities: entities,
                windowDecision: WindowTrackDecision(
                    visible: false,
                    orcaFrontmost: false,
                    orcaAppKitFrame: nil,
                    stageAppKitFrame: nil,
                    reason: reason,
                    activeHost: nil,
                    activeHostName: nil,
                    activeHostPID: nil
                ),
                unrecognizedHostHints: [:],
                reason: reason
            )
        }

        // Global suppression gates apply to both follow and desktop modes.
        if !context.enabled || snapshot.runtimeState == .disabled {
            return makeSuppressedResult(reason: "disabled")
        }
        if snapshot.runtimeState == .paused {
            return makeSuppressedResult(reason: "paused")
        }
        if context.isScreenLocked {
            return makeSuppressedResult(reason: "screen_locked")
        }
        if context.isFullscreenOccluded {
            return makeSuppressedResult(reason: "fullscreen_occluded")
        }

        // Determine effective frontmost candidate while guarding against hover/drag/menu/Settings flicker.
        // When our own accessory app (`ownPID`) is frontmost (e.g., Settings window open alongside a host app,
        // or immediately after closing Settings while macOS keeps the accessory app frontmost), look through
        // our own windows to the topmost regular same-UID window in z-order so active host pets never vanish.
        let ownAppFrontmost = (context.frontmost?.pid == context.ownPID)
        let keepPrevious = (ownAppFrontmost && (context.isInteracting || context.wasHostFrontmost))
            || (context.isInteracting && context.wasHostFrontmost)
        let effectiveFrontmost: HostProcessCandidate? = {
            if keepPrevious, let prevPID = context.previousActiveHostPID,
               let prevCandidate = context.runningCandidates.first(where: {
                   $0.pid == prevPID && !$0.isTerminated && $0.uid == context.currentUID
               }) {
                return prevCandidate
            }
            if ownAppFrontmost {
                for w in context.windows {
                    guard w.layer == 0, w.alpha > 0.05, w.ownerPID != context.ownPID else { continue }
                    if let candidate = context.runningCandidates.first(where: {
                        $0.pid == w.ownerPID && $0.isRegularApp && !$0.isHidden && !$0.isTerminated && $0.uid == context.currentUID
                    }) {
                        return candidate
                    }
                }
            }
            return context.frontmost
        }()

        // Helper: extract bindings associated with active sessions (or fallback when sessions list is empty).
        func entityBindings(for spec: DisplayEntitySpec) -> [HostBinding] {
            let activeSessions = spec.sessions.filter { $0.urgency.isActive }
            if !activeSessions.isEmpty {
                return activeSessions.compactMap {
                    resolvedSessionBinding(session: $0, parentOrcaBinding: spec.parentOrcaBinding)
                }
            }
            if !spec.sessions.isEmpty {
                return spec.sessions.compactMap {
                    resolvedSessionBinding(session: $0, parentOrcaBinding: spec.parentOrcaBinding)
                }
            }
            if let fallback = spec.fallbackBinding {
                return [fallback]
            }
            return []
        }

        func hasAnyReliableBinding(_ bindings: [HostBinding]) -> Bool {
            for binding in bindings {
                if case .success = validateBindingStructure(binding, customHostApps: context.customHostApps) {
                    return true
                }
            }
            return false
        }

        func matchedFrontmostCandidate(for bindings: [HostBinding]) -> (candidate: HostProcessCandidate?, failure: HostVerificationFailure?) {
            guard let front = effectiveFrontmost, front.pid > 0, !front.isTerminated else {
                return (nil, nil)
            }
            var firstFailure: HostVerificationFailure?
            var anyMatchedInBackground = false
            for binding in bindings {
                let resolution = resolveVerifiedProcess(
                    binding: binding,
                    runningCandidates: context.runningCandidates,
                    currentUID: context.currentUID,
                    customHostApps: context.customHostApps,
                    toleranceMs: context.toleranceMs
                )
                switch resolution {
                case .matched(let candidate):
                    if candidate.pid == front.pid {
                        return (candidate, nil)
                    }
                    anyMatchedInBackground = true
                case .rejected(let failure, _):
                    if firstFailure == nil {
                        firstFailure = failure
                    }
                }
            }
            return (nil, anyMatchedInBackground ? nil : firstFailure)
        }

        var entities: [EntityDisplayState] = []
        var visibleEntityIds: [String] = []
        var unrecognizedHints: [String: String] = [:]
        var matchedFrontmostHost: HostProcessCandidate?
        var anyBoundMatch = false
        var anyUnboundTemp = false
        var anyPinnedFallback = false
        var anyKeepWorkingFallback = false
        var keepWorkingHostFrame: CGRect? = nil
        var keepWorkingStageFrame: CGRect? = nil
        var anyActiveOrPinned = false

        // Pre-compute frontmost host window state once when follow mode might track a host window.
        var hostWindowState: (checked: Bool, frame: CGRect?, stageFrame: CGRect?, failureReason: String?) = (false, nil, nil, nil)
        func checkFrontmostWindow(for host: HostProcessCandidate) -> (frame: CGRect?, stageFrame: CGRect?, failureReason: String?) {
            if hostWindowState.checked {
                return (hostWindowState.frame, hostWindowState.stageFrame, hostWindowState.failureReason)
            }
            guard !host.isHidden,
                  let best = bestWindow(in: context.windows, matchingHostPID: host.pid, fallbackOwnerName: nil) else {
                hostWindowState = (true, nil, nil, "host_window_not_visible")
                return (nil, nil, "host_window_not_visible")
            }
            let hostAppKit = convertCGToAppKit(cgRect: best.window.cgBounds, primaryScreenHeight: context.primaryScreenHeight)
            let stageAppKit = makeStageFrame(
                fromAppKitHostFrame: hostAppKit,
                stageHeight: context.stageHeight,
                bottomInset: context.bottomInset
            )
            if !context.isInteracting {
                let bottomStripCG = CGRect(
                    x: best.window.cgBounds.minX,
                    y: best.window.cgBounds.maxY - min(120.0, best.window.cgBounds.height),
                    width: best.window.cgBounds.width,
                    height: min(120.0, best.window.cgBounds.height)
                )
                let stripArea = max(1.0, bottomStripCG.width * bottomStripCG.height)
                for idx in 0..<best.index {
                    let other = context.windows[idx]
                    guard other.layer == 0, other.alpha > 0.05 else { continue }
                    if other.ownerPID == host.pid || other.ownerPID == context.ownPID { continue }
                    let overlap = bottomStripCG.intersection(other.cgBounds)
                    if !overlap.isNull && !overlap.isEmpty {
                        let ratio = (overlap.width * overlap.height) / stripArea
                        if ratio >= 0.45 {
                            let occl = "occluded_by_\(other.ownerName)"
                            hostWindowState = (true, hostAppKit, stageAppKit, occl)
                            return (hostAppKit, stageAppKit, occl)
                        }
                    }
                }
            }
            hostWindowState = (true, hostAppKit, stageAppKit, nil)
            return (hostAppKit, stageAppKit, nil)
        }

        for spec in specs {
            let winner = winningSession(in: spec.sessions, activeOnly: true)
                ?? winningSession(in: spec.sessions, activeOnly: false)
            let winnerBinding = winner.map {
                resolvedSessionBinding(session: $0, parentOrcaBinding: spec.parentOrcaBinding)
            } ?? spec.fallbackBinding

            if spec.hidden {
                entities.append(EntityDisplayState(
                    entityId: spec.entityId,
                    target: spec.target,
                    harness: spec.harness,
                    urgency: spec.urgency,
                    activity: spec.activity,
                    badgeCount: spec.badgeCount,
                    winningSessionKey: winner?.key,
                    winningHostBinding: winnerBinding,
                    visible: false,
                    temporarilyVisibleUnbound: false,
                    matchedHostPID: nil,
                    matchedHostBundleId: nil,
                    hostHintMessage: nil,
                    reason: "hidden"
                ))
                continue
            }

            if spec.nestedAllSuppressed && !spec.pinned {
                entities.append(EntityDisplayState(
                    entityId: spec.entityId,
                    target: spec.target,
                    harness: spec.harness,
                    urgency: spec.urgency,
                    activity: spec.activity,
                    badgeCount: spec.badgeCount,
                    winningSessionKey: winner?.key,
                    winningHostBinding: winnerBinding,
                    visible: false,
                    temporarilyVisibleUnbound: false,
                    matchedHostPID: nil,
                    matchedHostBundleId: nil,
                    hostHintMessage: nil,
                    reason: "nested_orca_suppressed"
                ))
                continue
            }

            let isActive = spec.urgency.isActive
            let isInActiveInteraction = interactionParticipantIds.contains(spec.entityId)
            if !isActive && !spec.pinned && !isInActiveInteraction {
                entities.append(EntityDisplayState(
                    entityId: spec.entityId,
                    target: spec.target,
                    harness: spec.harness,
                    urgency: spec.urgency,
                    activity: spec.activity,
                    badgeCount: spec.badgeCount,
                    winningSessionKey: winner?.key,
                    winningHostBinding: winnerBinding,
                    visible: false,
                    temporarilyVisibleUnbound: false,
                    matchedHostPID: nil,
                    matchedHostBundleId: nil,
                    hostHintMessage: nil,
                    reason: "idle"
                ))
                continue
            }

            anyActiveOrPinned = true
            let bindings = entityBindings(for: spec)
            let reliable = hasAnyReliableBinding(bindings)

            if context.displayMode == .desktop {
                let entityHint: String? = (isActive && !reliable) ? hintText : nil
                if let entityHint {
                    unrecognizedHints[spec.entityId] = entityHint
                }
                visibleEntityIds.append(spec.entityId)
                entities.append(EntityDisplayState(
                    entityId: spec.entityId,
                    target: spec.target,
                    harness: spec.harness,
                    urgency: spec.urgency,
                    activity: spec.activity,
                    badgeCount: spec.badgeCount,
                    winningSessionKey: winner?.key,
                    winningHostBinding: winnerBinding,
                    visible: true,
                    temporarilyVisibleUnbound: (isActive && !reliable),
                    matchedHostPID: nil,
                    matchedHostBundleId: nil,
                    hostHintMessage: entityHint,
                    reason: isInActiveInteraction && !isActive ? "interaction" : "desktop"
                ))
                continue
            }

            // Follow mode
            let match = matchedFrontmostCandidate(for: bindings)
            if let candidate = match.candidate {
                let winCheck = checkFrontmostWindow(for: candidate)
                if winCheck.failureReason == nil {
                    anyBoundMatch = true
                    matchedFrontmostHost = candidate
                    visibleEntityIds.append(spec.entityId)
                    entities.append(EntityDisplayState(
                        entityId: spec.entityId,
                        target: spec.target,
                        harness: spec.harness,
                        urgency: spec.urgency,
                        activity: spec.activity,
                        badgeCount: spec.badgeCount,
                        winningSessionKey: winner?.key,
                        winningHostBinding: winnerBinding,
                        visible: true,
                        temporarilyVisibleUnbound: false,
                        matchedHostPID: candidate.pid,
                        matchedHostBundleId: candidate.infoPlistBundleId ?? candidate.bundleId,
                        hostHintMessage: nil,
                        reason: "host_frontmost"
                    ))
                } else if spec.pinned {
                    anyPinnedFallback = true
                    visibleEntityIds.append(spec.entityId)
                    entities.append(EntityDisplayState(
                        entityId: spec.entityId,
                        target: spec.target,
                        harness: spec.harness,
                        urgency: spec.urgency,
                        activity: spec.activity,
                        badgeCount: spec.badgeCount,
                        winningSessionKey: winner?.key,
                        winningHostBinding: winnerBinding,
                        visible: true,
                        temporarilyVisibleUnbound: false,
                        matchedHostPID: nil,
                        matchedHostBundleId: nil,
                        hostHintMessage: nil,
                        reason: "pinned_always_visible"
                    ))
                } else {
                    entities.append(EntityDisplayState(
                        entityId: spec.entityId,
                        target: spec.target,
                        harness: spec.harness,
                        urgency: spec.urgency,
                        activity: spec.activity,
                        badgeCount: spec.badgeCount,
                        winningSessionKey: winner?.key,
                        winningHostBinding: winnerBinding,
                        visible: false,
                        temporarilyVisibleUnbound: false,
                        matchedHostPID: candidate.pid,
                        matchedHostBundleId: candidate.infoPlistBundleId ?? candidate.bundleId,
                        hostHintMessage: nil,
                        reason: winCheck.failureReason ?? "host_window_not_visible"
                    ))
                }
                continue
            }

            if isActive && !reliable {
                anyUnboundTemp = true
                unrecognizedHints[spec.entityId] = hintText
                visibleEntityIds.append(spec.entityId)
                entities.append(EntityDisplayState(
                    entityId: spec.entityId,
                    target: spec.target,
                    harness: spec.harness,
                    urgency: spec.urgency,
                    activity: spec.activity,
                    badgeCount: spec.badgeCount,
                    winningSessionKey: winner?.key,
                    winningHostBinding: winnerBinding,
                    visible: true,
                    temporarilyVisibleUnbound: true,
                    matchedHostPID: nil,
                    matchedHostBundleId: nil,
                    hostHintMessage: hintText,
                    reason: "unbound_temporary_visible"
                ))
                continue
            }

            let isKeepWorkingActive = (spec.urgency == .working || spec.urgency == .asking)
                && context.keepVisibleWhileWorkingEntityIds.contains(spec.entityId)
            if isKeepWorkingActive {
                anyKeepWorkingFallback = true
                // If this working entity's verified bound host still has an on-screen window,
                // keep its geometry handy as a clean anchor fallback.
                if keepWorkingHostFrame == nil {
                    for binding in bindings {
                        if case .matched(let bgHost) = resolveVerifiedProcess(
                            binding: binding,
                            runningCandidates: context.runningCandidates,
                            currentUID: context.currentUID,
                            customHostApps: context.customHostApps,
                            toleranceMs: context.toleranceMs
                        ), !bgHost.isHidden,
                           let best = bestWindow(in: context.windows, matchingHostPID: bgHost.pid, fallbackOwnerName: nil) {
                            let bgAppKit = convertCGToAppKit(cgRect: best.window.cgBounds, primaryScreenHeight: context.primaryScreenHeight)
                            keepWorkingHostFrame = bgAppKit
                            keepWorkingStageFrame = makeStageFrame(
                                fromAppKitHostFrame: bgAppKit,
                                stageHeight: context.stageHeight,
                                bottomInset: context.bottomInset
                            )
                            break
                        }
                    }
                }
                visibleEntityIds.append(spec.entityId)
                entities.append(EntityDisplayState(
                    entityId: spec.entityId,
                    target: spec.target,
                    harness: spec.harness,
                    urgency: spec.urgency,
                    activity: spec.activity,
                    badgeCount: spec.badgeCount,
                    winningSessionKey: winner?.key,
                    winningHostBinding: winnerBinding,
                    visible: true,
                    temporarilyVisibleUnbound: false,
                    matchedHostPID: nil,
                    matchedHostBundleId: nil,
                    hostHintMessage: nil,
                    reason: "working_keep_visible"
                ))
                continue
            }

            if spec.pinned || isInActiveInteraction {
                anyPinnedFallback = true
                visibleEntityIds.append(spec.entityId)
                entities.append(EntityDisplayState(
                    entityId: spec.entityId,
                    target: spec.target,
                    harness: spec.harness,
                    urgency: spec.urgency,
                    activity: spec.activity,
                    badgeCount: spec.badgeCount,
                    winningSessionKey: winner?.key,
                    winningHostBinding: winnerBinding,
                    visible: true,
                    temporarilyVisibleUnbound: false,
                    matchedHostPID: nil,
                    matchedHostBundleId: nil,
                    hostHintMessage: nil,
                    reason: spec.pinned ? "pinned_always_visible" : "interaction"
                ))
                continue
            }

            let missReason: String
            switch match.failure {
            case .pidReuseDetected, .pidMismatch:
                missReason = "host_pid_mismatch"
            case .hostNotRunning:
                missReason = "host_not_running"
            case .ambiguousMultipleInstances:
                missReason = "host_ambiguous"
            default:
                missReason = "host_not_frontmost"
            }
            entities.append(EntityDisplayState(
                entityId: spec.entityId,
                target: spec.target,
                harness: spec.harness,
                urgency: spec.urgency,
                activity: spec.activity,
                badgeCount: spec.badgeCount,
                winningSessionKey: winner?.key,
                winningHostBinding: winnerBinding,
                visible: false,
                temporarilyVisibleUnbound: false,
                matchedHostPID: nil,
                matchedHostBundleId: nil,
                hostHintMessage: nil,
                reason: missReason
            ))
        }

        // Enforce unique-Bot `maxVisiblePets` cap with deterministic priority when configured.
        if let maxCap = context.maxVisiblePets, visibleEntityIds.count > max(1, maxCap) {
            let specById = Dictionary(uniqueKeysWithValues: specs.map { ($0.entityId, $0) })
            let candidates: [StageUniqueBotCapResolver.Candidate] = entities.compactMap { ent in
                guard ent.visible else { return nil }
                let spec = specById[ent.entityId]
                let latestMs = spec?.sessions.map(\.occurredAtMs).max() ?? 0
                return StageUniqueBotCapResolver.Candidate(
                    entityId: ent.entityId,
                    urgency: ent.urgency,
                    keepVisibleWhileWorking: context.keepVisibleWhileWorkingEntityIds.contains(ent.entityId),
                    isPinned: spec?.pinned ?? false,
                    latestOccurredAtMs: latestMs
                )
            }
            let allowed = StageUniqueBotCapResolver.selectVisibleEntityIds(from: candidates, maxVisiblePets: maxCap)
            visibleEntityIds = visibleEntityIds.filter { allowed.contains($0) }
            entities = entities.map { ent in
                guard ent.visible, !allowed.contains(ent.entityId) else { return ent }
                return EntityDisplayState(
                    entityId: ent.entityId,
                    target: ent.target,
                    harness: ent.harness,
                    urgency: ent.urgency,
                    activity: ent.activity,
                    badgeCount: ent.badgeCount,
                    winningSessionKey: ent.winningSessionKey,
                    winningHostBinding: ent.winningHostBinding,
                    visible: false,
                    temporarilyVisibleUnbound: false,
                    matchedHostPID: ent.matchedHostPID,
                    matchedHostBundleId: ent.matchedHostBundleId,
                    hostHintMessage: ent.hostHintMessage,
                    reason: "max_visible_pets_cap"
                )
            }
        }

        // Compose stage window decision
        if context.displayMode == .desktop {
            let visible = !visibleEntityIds.isEmpty
            let reason = visible ? "desktop" : "stage_idle"
            return StageDisplayDecision(
                visible: visible,
                visibleEntityIds: visibleEntityIds,
                entities: entities,
                windowDecision: WindowTrackDecision(
                    visible: visible,
                    orcaFrontmost: false,
                    orcaAppKitFrame: safeFallbackFrame,
                    stageAppKitFrame: fallbackStageFrame,
                    reason: reason,
                    activeHost: "standalone",
                    activeHostName: "Desktop"
                ),
                unrecognizedHostHints: unrecognizedHints,
                reason: reason
            )
        }

        if anyBoundMatch, let host = matchedFrontmostHost {
            let canonicalBundle = host.infoPlistBundleId ?? host.bundleId
            let hostId = presetId(forHostBundleId: canonicalBundle) ?? "custom"
            let hostName = displayName(forHostBundleId: canonicalBundle)
                ?? (host.appName.isEmpty ? hostId : host.appName)
            let isOrca = canonicalBundle?.lowercased() == orcaBundleID
            return StageDisplayDecision(
                visible: true,
                visibleEntityIds: visibleEntityIds,
                entities: entities,
                windowDecision: WindowTrackDecision(
                    visible: true,
                    orcaFrontmost: isOrca,
                    orcaAppKitFrame: hostWindowState.frame,
                    stageAppKitFrame: hostWindowState.stageFrame,
                    reason: "ok",
                    activeHost: hostId,
                    activeHostName: hostName,
                    activeHostPID: host.pid
                ),
                unrecognizedHostHints: unrecognizedHints,
                reason: "ok"
            )
        }

        if anyUnboundTemp || anyKeepWorkingFallback || anyPinnedFallback {
            let reason: String = {
                if anyKeepWorkingFallback { return "working_keep_visible" }
                if anyUnboundTemp { return "unbound_temporary_visible" }
                return "pinned_always_visible"
            }()
            let resolvedFrame = keepWorkingHostFrame ?? safeFallbackFrame
            let resolvedStage = keepWorkingStageFrame ?? fallbackStageFrame
            return StageDisplayDecision(
                visible: true,
                visibleEntityIds: visibleEntityIds,
                entities: entities,
                windowDecision: WindowTrackDecision(
                    visible: true,
                    orcaFrontmost: false,
                    orcaAppKitFrame: resolvedFrame,
                    stageAppKitFrame: resolvedStage,
                    reason: reason,
                    activeHost: anyKeepWorkingFallback ? "working" : (anyUnboundTemp ? "unbound" : "pinned"),
                    activeHostName: anyKeepWorkingFallback ? "Working" : (anyUnboundTemp ? hintText : "Pinned")
                ),
                unrecognizedHostHints: unrecognizedHints,
                reason: reason
            )
        }

        let idleReason = anyActiveOrPinned
            ? (hostWindowState.failureReason ?? "host_not_frontmost")
            : "stage_idle"
        return StageDisplayDecision(
            visible: false,
            visibleEntityIds: [],
            entities: entities,
            windowDecision: WindowTrackDecision(
                visible: false,
                orcaFrontmost: false,
                orcaAppKitFrame: hostWindowState.frame,
                stageAppKitFrame: hostWindowState.stageFrame,
                reason: idleReason,
                activeHost: nil,
                activeHostName: nil,
                activeHostPID: nil
            ),
            unrecognizedHostHints: unrecognizedHints,
            reason: idleReason
        )
    }

    private static func makeStageFrame(
        fromAppKitHostFrame hostFrame: CGRect,
        stageHeight: CGFloat,
        bottomInset: CGFloat
    ) -> CGRect {
        let clampedStageHeight = min(stageHeight, max(120.0, hostFrame.height))
        return CGRect(
            x: hostFrame.minX.rounded(),
            y: (hostFrame.minY + bottomInset).rounded(),
            width: hostFrame.width.rounded(),
            height: clampedStageHeight.rounded()
        )
    }

    private static func bestWindow(
        in windows: [CGWindowSnapshot],
        matchingHostPID: Int32?,
        fallbackOwnerName: String?
    ) -> (index: Int, window: CGWindowSnapshot)? {
        var bestIndex: Int?
        var bestWin: CGWindowSnapshot?
        var bestArea: CGFloat = 0

        for (idx, w) in windows.enumerated() {
            guard w.layer == 0, w.alpha > 0.01 else { continue }
            guard w.cgBounds.width >= minOrcaWidth, w.cgBounds.height >= minOrcaHeight else { continue }
            let matchesPID = (matchingHostPID != nil && w.ownerPID == matchingHostPID)
            let matchesName = (matchingHostPID == nil && fallbackOwnerName != nil && w.ownerName == fallbackOwnerName)
            guard matchesPID || matchesName else { continue }
            let area = w.cgBounds.width * w.cgBounds.height
            if area > bestArea {
                bestArea = area
                bestIndex = idx
                bestWin = w
            }
        }
        guard let bestIndex, let bestWin else { return nil }
        return (bestIndex, bestWin)
    }
}
