import CoreGraphics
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

public enum WindowTrackerCore {
    public static let orcaBundleID = "com.stablyai.orca"
    public static let minOrcaWidth: CGFloat = 360.0
    public static let minOrcaHeight: CGFloat = 240.0
    public static let defaultStageHeight: CGFloat = 240.0
    public static let defaultBottomInset: CGFloat = 3.0

    /// Built-in desktop agent hosts verified against real macOS app bundles and official vendor docs:
    /// - Orca: `com.stablyai.orca` (verified locally)
    /// - Codex / unified ChatGPT macOS app: `com.openai.codex` (verified locally; standalone Codex merged keeping `com.openai.codex`)
    /// - Claude Desktop: `com.anthropic.claudefordesktop` (official Anthropic MDM docs)
    /// - DeepSeek Harness: `com.deepseek.dsh` (verified locally)
    /// - Cursor: `com.todesktop.230313mzl4w4u92` (official Cursor bundle ID)
    /// - Antigravity: `com.google.antigravity` (verified locally)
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
        )
    ]

    public static let defaultAllowedHostBundleIds: Set<String> = {
        var ids = Set<String>()
        for preset in defaultHostPresets {
            ids.formUnion(preset.bundleIds)
        }
        return ids
    }()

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
