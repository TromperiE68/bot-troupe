import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

final class OrcaWindowTracker {
    static let orcaBundleID = "com.stablyai.orca"

    var onDecision: ((WindowTrackDecision, [CGRect]) -> Void)?

    private var timer: DispatchSourceTimer?
    private var currentIntervalMs: Int = 350
    private var isEnabled: Bool = true
    private var hasActiveBots: Bool = false
    private var hostMode: HostMode = .hosts
    private var customHostApps: [String] = []
    private var hideInFullscreen: Bool = true
    private var isInteracting: Bool = false
    private var interactionGraceUntil: Double = 0.0
    private var wasHostFrontmost: Bool = false
    private var lastActiveHostPID: Int32? = nil
    private var lastHostFrame: CGRect?
    private var frameMotionBurstUntil: Double = 0.0
    private let ownPID: Int32 = ProcessInfo.processInfo.processIdentifier
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []

    public private(set) var lastDecision = WindowTrackDecision(
        visible: false,
        orcaFrontmost: false,
        orcaAppKitFrame: nil,
        stageAppKitFrame: nil,
        reason: "initializing"
    )

    public private(set) var lastScreenFrames: [CGRect] = []
    public private(set) var lastFullScreenFrames: [CGRect] = []
    public private(set) var fullscreenDisplayIDs: Set<CGDirectDisplayID> = []
    public private(set) var isFullscreenHidden: Bool = false

    func isFullscreen(on screen: NSScreen?) -> Bool {
        guard !fullscreenDisplayIDs.isEmpty else { return false }
        guard let screen else { return isFullscreenHidden }
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return false
        }
        return fullscreenDisplayIDs.contains(CGDirectDisplayID(num.uint32Value))
    }

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification
        ]
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.pollNow()
            }
            workspaceObservers.append(obs)
        }

        // Recover anchored/docked pets immediately when external displays are connected or disconnected
        let screenObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.pollNow()
        }
        appObservers.append(screenObs)

        rescheduleTimer(intervalMs: 250)
        pollNow()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        for obs in appObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        appObservers.removeAll()
    }

    func updateInputs(
        enabled: Bool,
        hasActiveBots: Bool,
        hostMode: HostMode? = nil,
        customHostApps: [String]? = nil,
        hideInFullscreen: Bool? = nil
    ) {
        let nextMode = hostMode ?? self.hostMode
        let nextCustom = customHostApps ?? self.customHostApps
        let nextHideFS = hideInFullscreen ?? self.hideInFullscreen
        let changed = (self.isEnabled != enabled)
            || (self.hasActiveBots != hasActiveBots)
            || (self.hostMode != nextMode)
            || (self.customHostApps != nextCustom)
            || (self.hideInFullscreen != nextHideFS)
        self.isEnabled = enabled
        self.hasActiveBots = hasActiveBots
        self.hostMode = nextMode
        self.customHostApps = nextCustom
        self.hideInFullscreen = nextHideFS
        if changed {
            pollNow()
        }
    }

    @discardableResult
    static func activateHostApp(
        hostHint: String?,
        hostMode: HostMode = .hosts,
        customHostApps: [String] = []
    ) -> (activated: Bool, bundleId: String?) {
        let running = NSWorkspace.shared.runningApplications
        let lowerHint = hostHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func matchApp(_ app: NSRunningApplication, target: String) -> Bool {
            let bundle = app.bundleIdentifier?.lowercased() ?? ""
            let name = app.localizedName?.lowercased() ?? ""
            if bundle == target || name == target {
                return true
            }
            if let matched = WindowTrackerCore.matchHostApp(
                bundleId: app.bundleIdentifier,
                appName: app.localizedName,
                hostMode: hostMode == .standalone ? .hosts : hostMode,
                customHostApps: customHostApps
            ) {
                return matched.id.lowercased() == target || matched.displayName.lowercased() == target
            }
            return false
        }

        var targetApp: NSRunningApplication? = nil
        if let lowerHint, !lowerHint.isEmpty {
            targetApp = running.first { matchApp($0, target: lowerHint) }
        }
        if targetApp == nil {
            targetApp = running.first { $0.bundleIdentifier?.lowercased() == Self.orcaBundleID }
        }
        guard let app = targetApp else {
            return (false, nil)
        }
        if app.isHidden {
            app.unhide()
        }
        let ok = app.activate(options: [.activateIgnoringOtherApps])
        return (ok, app.bundleIdentifier)
    }

    func setInteracting(_ active: Bool, graceSec: Double = 0.15) {
        let now = Date().timeIntervalSince1970
        if active {
            isInteracting = true
            interactionGraceUntil = max(interactionGraceUntil, now + graceSec)
        } else {
            isInteracting = false
            interactionGraceUntil = now + graceSec
        }
    }

    func pollNow() {
        let now = Date().timeIntervalSince1970
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontPID = frontApp?.processIdentifier

        let screens = NSScreen.screens
        let visibleFrames = screens.map { $0.visibleFrame }
        lastScreenFrames = visibleFrames
        lastFullScreenFrames = screens.map { $0.frame }

        let primaryScreenHeight: CGFloat = {
            if let primary = screens.first(where: { $0.frame.origin == .zero }) {
                return primary.frame.height
            }
            return screens.first?.frame.height ?? 1080.0
        }()

        let activeScreenVisibleFrame: CGRect? = {
            let mouse = NSEvent.mouseLocation
            if let underCursor = screens.first(where: { $0.frame.contains(mouse) }) {
                return underCursor.visibleFrame
            }
            return NSScreen.main?.visibleFrame ?? screens.first?.visibleFrame
        }()

        let matchedHosts: [RunningHostApp]
        let snapshots: [CGWindowSnapshot]
        if hostMode == .standalone {
            matchedHosts = []
            snapshots = (hideInFullscreen && isEnabled && hasActiveBots) ? fetchWindowSnapshots() : []
        } else {
            var collected: [RunningHostApp] = []
            for app in NSWorkspace.shared.runningApplications {
                if app.activationPolicy != .regular && app.bundleIdentifier != Self.orcaBundleID {
                    continue
                }
                guard let match = WindowTrackerCore.matchHostApp(
                    bundleId: app.bundleIdentifier,
                    appName: app.localizedName,
                    hostMode: hostMode,
                    customHostApps: customHostApps
                ) else {
                    continue
                }
                collected.append(RunningHostApp(
                    pid: app.processIdentifier,
                    bundleId: app.bundleIdentifier,
                    appName: app.localizedName ?? match.displayName,
                    hostId: match.id,
                    displayName: match.displayName,
                    isHidden: app.isHidden
                ))
            }
            matchedHosts = collected
            let hasFrontCandidate = matchedHosts.contains { $0.pid == frontPID && !$0.isHidden }
                || (frontPID == ownPID && lastActiveHostPID != nil)
            let needSnapshotsForFullscreen = hideInFullscreen && isEnabled && hasActiveBots
            snapshots = (hasFrontCandidate || hostMode == .orca || needSnapshotsForFullscreen) ? fetchWindowSnapshots() : []
        }

        // Detect fullscreen occlusion independently per display (never hide a secondary-screen pet when only the main display is fullscreen).
        var nextFullscreenDisplayIDs: Set<CGDirectDisplayID> = []
        if hideInFullscreen && isEnabled && hasActiveBots,
           let frontPID,
           frontPID != ownPID {
            let frontBundle = frontApp?.bundleIdentifier
            var allowedBundles = WindowTrackerCore.defaultAllowedHostBundleIds
            for raw in customHostApps {
                let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !lower.isEmpty { allowedBundles.insert(lower) }
            }
            let frontAppKitWindows = snapshots
                .filter { $0.ownerPID == frontPID && $0.layer == 0 && $0.alpha > 0.05 }
                .map { WindowTrackerCore.convertCGToAppKit(cgRect: $0.cgBounds, primaryScreenHeight: primaryScreenHeight) }
            let dockWindows = snapshots
                .filter { $0.ownerName == "Dock" && $0.layer == 0 && $0.alpha > 0.5 }
                .map { WindowTrackerCore.convertCGToAppKit(cgRect: $0.cgBounds, primaryScreenHeight: primaryScreenHeight) }

            for screen in screens {
                let sFrame = screen.frame
                let safeTop: CGFloat = {
                    if #available(macOS 12.0, *) {
                        return screen.safeAreaInsets.top
                    }
                    return 0.0
                }()
                let candidateWindow = frontAppKitWindows
                    .filter { $0.intersects(sFrame) }
                    .max { a, b in
                        let ia = a.intersection(sFrame)
                        let ib = b.intersection(sFrame)
                        return (ia.width * ia.height) < (ib.width * ib.height)
                    }
                // Dock full overlay check must verify BOTH origin and size on this specific screen.
                let dockHasFullOverlay = dockWindows.contains { rect in
                    abs(rect.origin.x - sFrame.origin.x) <= 2.0
                        && abs(rect.origin.y - sFrame.origin.y) <= 2.0
                        && rect.width >= sFrame.width - 2.0
                        && rect.height >= sFrame.height - 2.0
                }
                if WindowTrackerCore.isFullscreenOccluded(
                    frontWindowBounds: candidateWindow,
                    frontBundleId: frontBundle,
                    screenFrame: sFrame,
                    screenVisibleFrame: screen.visibleFrame,
                    safeAreaTop: safeTop,
                    dockHasFullOverlay: dockHasFullOverlay,
                    allowedHostBundleIds: allowedBundles
                ) {
                    if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                        nextFullscreenDisplayIDs.insert(CGDirectDisplayID(num.uint32Value))
                    }
                }
            }
        }
        fullscreenDisplayIDs = nextFullscreenDisplayIDs
        isFullscreenHidden = !nextFullscreenDisplayIDs.isEmpty

        let effectiveInteracting = isInteracting || (now < interactionGraceUntil)
        let decision = WindowTrackerCore.evaluateHost(
            windows: snapshots,
            hostMode: hostMode,
            matchedHosts: matchedHosts,
            customHostApps: customHostApps,
            frontmostPID: frontPID,
            ownPID: ownPID,
            enabled: isEnabled,
            hasActiveBots: hasActiveBots,
            primaryScreenHeight: primaryScreenHeight,
            activeScreenVisibleFrame: activeScreenVisibleFrame,
            isInteracting: effectiveInteracting,
            wasHostFrontmost: wasHostFrontmost,
            previousActiveHostPID: lastActiveHostPID
        )

        if let nextFrame = decision.orcaAppKitFrame, let prevFrame = lastHostFrame {
            if abs(nextFrame.minX - prevFrame.minX) >= 1.0
                || abs(nextFrame.minY - prevFrame.minY) >= 1.0
                || abs(nextFrame.width - prevFrame.width) >= 1.0
                || abs(nextFrame.height - prevFrame.height) >= 1.0 {
                frameMotionBurstUntil = now + 1.2
            }
        }
        lastHostFrame = decision.orcaAppKitFrame
        wasHostFrontmost = (decision.activeHost != nil && hostMode != .standalone)
        if let pid = decision.activeHostPID {
            lastActiveHostPID = pid
        } else if decision.activeHost == nil {
            lastActiveHostPID = nil
        }
        lastDecision = decision

        // Low-power adaptive polling:
        // - standalone mode polls gently (1000ms) since there's no moving host window
        // - fast (80ms) only while active host window is moving/resizing
        // - steady frontmost polls at 280ms; backgrounded/idle polls at 420ms
        let desiredMs: Int
        if hostMode == .standalone {
            desiredMs = 1000
        } else if decision.activeHost != nil && isEnabled && hasActiveBots {
            desiredMs = (now < frameMotionBurstUntil) ? 80 : 280
        } else if decision.activeHost != nil {
            desiredMs = 320
        } else {
            desiredMs = 420
        }
        if desiredMs != currentIntervalMs {
            rescheduleTimer(intervalMs: desiredMs)
        }

        onDecision?(decision, visibleFrames)
    }

    private func rescheduleTimer(intervalMs: Int) {
        currentIntervalMs = intervalMs
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(40, intervalMs / 5))
        )
        t.setEventHandler { [weak self] in
            self?.pollNow()
        }
        t.resume()
        timer = t
    }

    private func fetchWindowSnapshots() -> [CGWindowSnapshot] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var result: [CGWindowSnapshot] = []
        result.reserveCapacity(rawList.count)

        for entry in rawList {
            let layer = entry[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue }
            let owner = entry[kCGWindowOwnerName as String] as? String ?? ""
            let pid = Int32(entry[kCGWindowOwnerPID as String] as? Int ?? 0)
            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 0.0
            let winNum = entry[kCGWindowNumber as String] as? Int ?? 0
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary else { continue }
            var rect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsDict, &rect) else { continue }
            result.append(CGWindowSnapshot(
                ownerName: owner,
                ownerPID: pid,
                layer: layer,
                alpha: alpha,
                cgBounds: rect,
                windowNumber: winNum
            ))
        }
        return result
    }
}
