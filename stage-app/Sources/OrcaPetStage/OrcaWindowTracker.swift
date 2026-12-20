import AppKit
import CoreGraphics
import Darwin
import Foundation
import OrcaPetStageCore

/// Live macOS running-process inspector backed by `NSWorkspace` and `libproc` (`PROC_PIDTBSDINFO` / `proc_pidpath`).
/// Cross-checks `Info.plist` `CFBundleIdentifier` with `O_NOFOLLOW` so spoofed or helper processes are rejected.
final class LiveHostProcessInspector: HostProcessInspecting, @unchecked Sendable {
    private static let maxInfoPlistBytes = 262_144

    func currentUserID() -> UInt32 {
        Darwin.getuid()
    }

    func runningCandidates() -> [HostProcessCandidate] {
        var result: [HostProcessCandidate] = []
        let apps = NSWorkspace.shared.runningApplications
        result.reserveCapacity(apps.count)
        for app in apps {
            if let candidate = inspect(app: app) {
                result.append(candidate)
            }
        }
        return result
    }

    func frontmostCandidate() -> HostProcessCandidate? {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        return inspect(app: app)
    }

    private func inspect(app: NSRunningApplication) -> HostProcessCandidate? {
        let pid = app.processIdentifier
        guard pid > 0, !app.isTerminated else { return nil }

        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        errno = 0
        let rc = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
        guard rc == bsdSize else {
            if errno == EPERM {
                // Another user owns this process; preserve placeholder so callers report userMismatch.
                return HostProcessCandidate(
                    pid: pid,
                    uid: UInt32.max,
                    bundleId: app.bundleIdentifier,
                    infoPlistBundleId: nil,
                    appName: app.localizedName ?? "",
                    executablePath: nil,
                    startedAtMs: nil,
                    isRegularApp: app.activationPolicy == .regular,
                    isHidden: app.isHidden,
                    isTerminated: false
                )
            }
            return nil
        }

        let startSecRaw = UInt64(bsdInfo.pbi_start_tvsec)
        let startUsecRaw = UInt64(bsdInfo.pbi_start_tvusec)
        let startedAtMs: Int64?
        if startSecRaw > 0 && startSecRaw < UInt64(StageProtocol.maxSafeJSONInteger / 1_000) {
            startedAtMs = Int64(startSecRaw) * 1_000 + Int64(min(startUsecRaw, 999_999) / 1_000)
        } else {
            startedAtMs = nil
        }

        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        let executablePath: String? = pathLen > 0 ? String(cString: pathBuf) : nil

        let infoPlistBundleId: String?
        if let executablePath,
           let appURL = WindowTrackerCore.topLevelInteractiveAppURL(forExecutablePath: executablePath) {
            infoPlistBundleId = Self.readInfoPlistBundleIdentifier(forAppURL: appURL)
        } else {
            infoPlistBundleId = nil
        }

        return HostProcessCandidate(
            pid: pid,
            uid: bsdInfo.pbi_uid,
            bundleId: app.bundleIdentifier,
            infoPlistBundleId: infoPlistBundleId,
            appName: app.localizedName ?? "",
            executablePath: executablePath,
            startedAtMs: startedAtMs,
            isRegularApp: app.activationPolicy == .regular,
            isHidden: app.isHidden,
            isTerminated: app.isTerminated
        )
    }

    private static func readInfoPlistBundleIdentifier(forAppURL appURL: URL) -> String? {
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
        let fd = Darwin.open(infoURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              st.st_size <= maxInfoPlistBytes else {
            return nil
        }

        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), maxInfoPlistBytes))
        var buffer = [UInt8](repeating: 0, count: 8192)
        while data.count <= maxInfoPlistBytes {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if data.count > maxInfoPlistBytes { return nil }
        }
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let rawBundle = plist["CFBundleIdentifier"] as? String else {
            return nil
        }
        return WindowTrackerCore.validateReverseDNSBundleId(rawBundle)
    }
}

/// Live AppKit activator for an already-verified running application (never launches apps or guesses by name).
final class LiveHostAppActivator: HostAppActivating, @unchecked Sendable {
    func activate(pid: Int32, bundleId: String) -> Bool {
        guard pid > 0,
              let expectedBundle = WindowTrackerCore.validateReverseDNSBundleId(bundleId)?.lowercased(),
              let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated,
              app.activationPolicy == .regular,
              app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == expectedBundle else {
            return false
        }
        if app.isHidden {
            app.unhide()
        }
        return app.activate(options: [.activateIgnoringOtherApps])
    }
}

final class OrcaWindowTracker {
    static let orcaBundleID = "com.stablyai.orca"

    var onDecision: ((WindowTrackDecision, [CGRect]) -> Void)?
    var onDisplayDecision: ((StageDisplayDecision, [CGRect]) -> Void)?

    private let processInspector: HostProcessInspecting
    private let appActivator: HostAppActivating
    private var timer: DispatchSourceTimer?
    private var currentIntervalMs: Int = 350
    private var isEnabled: Bool = true
    private var hasActiveBots: Bool = false
    private var hostMode: HostMode = .hosts
    private var displayMode: DisplayMode = .follow
    private var currentSnapshot: Snapshot? = nil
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
    public private(set) var lastDisplayDecision: StageDisplayDecision? = nil

    public private(set) var lastScreenFrames: [CGRect] = []
    public private(set) var lastFullScreenFrames: [CGRect] = []
    public private(set) var fullscreenDisplayIDs: Set<CGDirectDisplayID> = []
    public private(set) var isFullscreenHidden: Bool = false

    init(
        processInspector: HostProcessInspecting = LiveHostProcessInspector(),
        appActivator: HostAppActivating = LiveHostAppActivator()
    ) {
        self.processInspector = processInspector
        self.appActivator = appActivator
    }

    static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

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
        hideInFullscreen: Bool? = nil,
        displayMode: DisplayMode? = nil
    ) {
        let nextDisplayMode: DisplayMode
        let nextMode: HostMode
        if let displayMode {
            nextDisplayMode = displayMode
            nextMode = displayMode.defaultHostMode
        } else if let hostMode {
            nextMode = hostMode
            nextDisplayMode = hostMode.displayMode
        } else {
            nextMode = self.hostMode
            nextDisplayMode = self.displayMode
        }
        let nextCustom = customHostApps ?? self.customHostApps
        let nextHideFS = hideInFullscreen ?? self.hideInFullscreen
        let changed = (self.isEnabled != enabled)
            || (self.hasActiveBots != hasActiveBots)
            || (self.hostMode != nextMode)
            || (self.displayMode != nextDisplayMode)
            || (self.customHostApps != nextCustom)
            || (self.hideInFullscreen != nextHideFS)
        self.isEnabled = enabled
        self.hasActiveBots = hasActiveBots
        self.hostMode = nextMode
        self.displayMode = nextDisplayMode
        self.customHostApps = nextCustom
        self.hideInFullscreen = nextHideFS
        if changed {
            pollNow()
        }
    }

    func updateSnapshot(
        _ snapshot: Snapshot?,
        displayMode: DisplayMode? = nil,
        enabled: Bool? = nil,
        customHostApps: [String]? = nil,
        hideInFullscreen: Bool? = nil
    ) {
        let nextDisplay = displayMode ?? self.displayMode
        let nextEnabled = enabled ?? self.isEnabled
        let nextCustom = customHostApps ?? self.customHostApps
        let nextHideFS = hideInFullscreen ?? self.hideInFullscreen
        let changed = (self.currentSnapshot != snapshot)
            || (self.displayMode != nextDisplay)
            || (self.isEnabled != nextEnabled)
            || (self.customHostApps != nextCustom)
            || (self.hideInFullscreen != nextHideFS)
        self.currentSnapshot = snapshot
        self.displayMode = nextDisplay
        self.hostMode = nextDisplay.defaultHostMode
        self.isEnabled = nextEnabled
        self.customHostApps = nextCustom
        self.hideInFullscreen = nextHideFS
        if let snapshot {
            self.hasActiveBots = snapshot.totalActiveSessions > 0
                || snapshot.harnesses.contains { $0.urgency.isActive || $0.pinnedAlwaysVisible }
        }
        if changed {
            pollNow()
        }
    }

    /// Evaluates `snapshot` live against current AppKit screens, lock state, fullscreen state, and verified processes.
    func evaluateDisplay(
        snapshot: Snapshot,
        displayMode: DisplayMode? = nil,
        customHostApps: [String]? = nil
    ) -> StageDisplayDecision {
        let now = Date().timeIntervalSince1970
        let mode = displayMode ?? self.displayMode
        let effectiveCustom = customHostApps ?? self.customHostApps
        let screens = NSScreen.screens
        let primaryScreenHeight = Self.primaryScreenHeight(for: screens)
        let activeScreen = Self.activeScreen(in: screens)
        let activeVisibleFrame = activeScreen?.visibleFrame
        let activeDisplayID = activeScreen.flatMap { Self.displayID(for: $0) }
        let frontCandidate = processInspector.frontmostCandidate()
        let running = processInspector.runningCandidates()
        let locked = Self.isScreenLocked()
        let needSnapshots = isEnabled && !locked && (mode == .follow || hideInFullscreen)
        let snapshots = needSnapshots ? fetchWindowSnapshots() : []
        let fsIDs = hideInFullscreen && isEnabled && !locked
            ? computeFullscreenDisplayIDs(
                screens: screens,
                frontPID: frontCandidate?.pid,
                frontBundleId: frontCandidate?.infoPlistBundleId ?? frontCandidate?.bundleId,
                snapshots: snapshots,
                primaryScreenHeight: primaryScreenHeight,
                customHostApps: effectiveCustom
            )
            : []
        let isActiveFullscreen = activeDisplayID.map { fsIDs.contains($0) } ?? !fsIDs.isEmpty
        let effectiveInteracting = isInteracting || (now < interactionGraceUntil)

        let context = StageDisplayContext(
            displayMode: mode,
            enabled: isEnabled,
            frontmost: frontCandidate,
            runningCandidates: running,
            windows: snapshots,
            ownPID: ownPID,
            currentUID: processInspector.currentUserID(),
            primaryScreenHeight: primaryScreenHeight,
            activeScreenVisibleFrame: activeVisibleFrame,
            isScreenLocked: locked,
            isFullscreenOccluded: isActiveFullscreen,
            customHostApps: effectiveCustom,
            isInteracting: effectiveInteracting,
            wasHostFrontmost: wasHostFrontmost,
            previousActiveHostPID: lastActiveHostPID
        )
        return WindowTrackerCore.evaluateDisplay(snapshot: snapshot, context: context)
    }

    static func focusHost(
        binding: HostBinding?,
        customHostApps: [String] = [],
        inspector: HostProcessInspecting = LiveHostProcessInspector(),
        activator: HostAppActivating = LiveHostAppActivator(),
        toleranceMs: Int64 = SessionAggregationPolicy.hostStartTimeToleranceMs
    ) -> HostActivationOutcome {
        WindowTrackerCore.focusHost(
            binding: binding,
            customHostApps: customHostApps,
            inspector: inspector,
            activator: activator,
            toleranceMs: toleranceMs
        )
    }

    static func focusTarget(
        _ target: PetTarget,
        in snapshot: Snapshot,
        customHostApps: [String] = [],
        inspector: HostProcessInspecting = LiveHostProcessInspector(),
        activator: HostAppActivating = LiveHostAppActivator(),
        toleranceMs: Int64 = SessionAggregationPolicy.hostStartTimeToleranceMs
    ) -> HostActivationOutcome {
        WindowTrackerCore.focusTarget(
            target: target,
            snapshot: snapshot,
            customHostApps: customHostApps,
            inspector: inspector,
            activator: activator,
            toleranceMs: toleranceMs
        )
    }

    static func focusSession(
        _ key: SessionKey,
        in snapshot: Snapshot,
        customHostApps: [String] = [],
        inspector: HostProcessInspecting = LiveHostProcessInspector(),
        activator: HostAppActivating = LiveHostAppActivator(),
        toleranceMs: Int64 = SessionAggregationPolicy.hostStartTimeToleranceMs
    ) -> HostActivationOutcome {
        WindowTrackerCore.focusSession(
            key: key,
            snapshot: snapshot,
            customHostApps: customHostApps,
            inspector: inspector,
            activator: activator,
            toleranceMs: toleranceMs
        )
    }

    /// Backwards-compatible wrapper hardened for v0.5.0:
    /// accepts ONLY a valid trusted reverse-DNS bundle ID, verifies same-user/regular/top-level/unique instance,
    /// and never falls back to Orca, never matches arbitrary app names, and never launches programs.
    @discardableResult
    static func activateHostApp(
        hostHint: String?,
        hostMode: HostMode = .hosts,
        customHostApps: [String] = [],
        inspector: HostProcessInspecting = LiveHostProcessInspector(),
        activator: HostAppActivating = LiveHostAppActivator()
    ) -> (activated: Bool, bundleId: String?) {
        guard let validBundle = WindowTrackerCore.validateReverseDNSBundleId(hostHint) else {
            return (false, nil)
        }
        if hostMode == .orca && validBundle.lowercased() != Self.orcaBundleID {
            return (false, nil)
        }
        let binding = HostBinding(
            bundleId: validBundle,
            confidence: .bundleOnly,
            verified: true
        )
        let outcome = focusHost(
            binding: binding,
            customHostApps: customHostApps,
            inspector: inspector,
            activator: activator
        )
        return (outcome.focused, outcome.bundleId)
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
        let screens = NSScreen.screens
        let visibleFrames = screens.map { $0.visibleFrame }
        lastScreenFrames = visibleFrames
        lastFullScreenFrames = screens.map { $0.frame }

        let primaryScreenHeight = Self.primaryScreenHeight(for: screens)
        let activeScreen = Self.activeScreen(in: screens)
        let activeScreenVisibleFrame = activeScreen?.visibleFrame
        let activeDisplayID = activeScreen.flatMap { Self.displayID(for: $0) }
        let effectiveInteracting = isInteracting || (now < interactionGraceUntil)

        // v0.5.0 Snapshot-driven path when a snapshot is attached (Tracks 09/10/13).
        if let snapshot = currentSnapshot {
            let locked = Self.isScreenLocked()
            let frontCandidate = processInspector.frontmostCandidate()
            let running = processInspector.runningCandidates()
            let needSnapshots = isEnabled && !locked && (displayMode == .follow || hideInFullscreen)
            let snapshots = needSnapshots ? fetchWindowSnapshots() : []
            let nextFullscreenDisplayIDs = (hideInFullscreen && isEnabled && !locked)
                ? computeFullscreenDisplayIDs(
                    screens: screens,
                    frontPID: frontCandidate?.pid,
                    frontBundleId: frontCandidate?.infoPlistBundleId ?? frontCandidate?.bundleId,
                    snapshots: snapshots,
                    primaryScreenHeight: primaryScreenHeight,
                    customHostApps: customHostApps
                )
                : []
            fullscreenDisplayIDs = nextFullscreenDisplayIDs
            isFullscreenHidden = !nextFullscreenDisplayIDs.isEmpty

            let isActiveFullscreen = activeDisplayID.map { nextFullscreenDisplayIDs.contains($0) }
                ?? !nextFullscreenDisplayIDs.isEmpty
            let context = StageDisplayContext(
                displayMode: displayMode,
                enabled: isEnabled,
                frontmost: frontCandidate,
                runningCandidates: running,
                windows: snapshots,
                ownPID: ownPID,
                currentUID: processInspector.currentUserID(),
                primaryScreenHeight: primaryScreenHeight,
                activeScreenVisibleFrame: activeScreenVisibleFrame,
                isScreenLocked: locked,
                isFullscreenOccluded: isActiveFullscreen,
                customHostApps: customHostApps,
                isInteracting: effectiveInteracting,
                wasHostFrontmost: wasHostFrontmost,
                previousActiveHostPID: lastActiveHostPID
            )
            let displayDecision = WindowTrackerCore.evaluateDisplay(snapshot: snapshot, context: context)
            let decision = displayDecision.windowDecision
            updateTrackingMotionAndInterval(
                now: now,
                decision: decision,
                isStandaloneMode: (displayMode == .desktop),
                hasActivity: displayDecision.visible
            )
            lastDisplayDecision = displayDecision
            lastDecision = decision
            onDisplayDecision?(displayDecision, visibleFrames)
            onDecision?(decision, visibleFrames)
            return
        }

        // Legacy path preserved for existing StageController callers until Track 13 wires Snapshot updates.
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontPID = frontApp?.processIdentifier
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

        let nextFullscreenDisplayIDs = (hideInFullscreen && isEnabled && hasActiveBots)
            ? computeFullscreenDisplayIDs(
                screens: screens,
                frontPID: frontPID,
                frontBundleId: frontApp?.bundleIdentifier,
                snapshots: snapshots,
                primaryScreenHeight: primaryScreenHeight,
                customHostApps: customHostApps
            )
            : []
        fullscreenDisplayIDs = nextFullscreenDisplayIDs
        isFullscreenHidden = !nextFullscreenDisplayIDs.isEmpty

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

        updateTrackingMotionAndInterval(
            now: now,
            decision: decision,
            isStandaloneMode: (hostMode == .standalone),
            hasActivity: hasActiveBots
        )
        lastDisplayDecision = nil
        lastDecision = decision
        onDecision?(decision, visibleFrames)
    }

    private func computeFullscreenDisplayIDs(
        screens: [NSScreen],
        frontPID: Int32?,
        frontBundleId: String?,
        snapshots: [CGWindowSnapshot],
        primaryScreenHeight: CGFloat,
        customHostApps: [String]
    ) -> Set<CGDirectDisplayID> {
        var nextFullscreenDisplayIDs: Set<CGDirectDisplayID> = []
        guard let frontPID, frontPID != ownPID else {
            return nextFullscreenDisplayIDs
        }
        var allowedBundles = WindowTrackerCore.defaultAllowedHostBundleIds
        allowedBundles.formUnion(WindowTrackerCore.validatedCustomHostBundleIds(from: customHostApps))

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
            let dockHasFullOverlay = dockWindows.contains { rect in
                abs(rect.origin.x - sFrame.origin.x) <= 2.0
                    && abs(rect.origin.y - sFrame.origin.y) <= 2.0
                    && rect.width >= sFrame.width - 2.0
                    && rect.height >= sFrame.height - 2.0
            }
            if WindowTrackerCore.isFullscreenOccluded(
                frontWindowBounds: candidateWindow,
                frontBundleId: frontBundleId,
                screenFrame: sFrame,
                screenVisibleFrame: screen.visibleFrame,
                safeAreaTop: safeTop,
                dockHasFullOverlay: dockHasFullOverlay,
                allowedHostBundleIds: allowedBundles
            ) {
                if let displayID = Self.displayID(for: screen) {
                    nextFullscreenDisplayIDs.insert(displayID)
                }
            }
        }
        return nextFullscreenDisplayIDs
    }

    private func updateTrackingMotionAndInterval(
        now: Double,
        decision: WindowTrackDecision,
        isStandaloneMode: Bool,
        hasActivity: Bool
    ) {
        if let nextFrame = decision.orcaAppKitFrame, let prevFrame = lastHostFrame {
            if abs(nextFrame.minX - prevFrame.minX) >= 1.0
                || abs(nextFrame.minY - prevFrame.minY) >= 1.0
                || abs(nextFrame.width - prevFrame.width) >= 1.0
                || abs(nextFrame.height - prevFrame.height) >= 1.0 {
                frameMotionBurstUntil = now + 1.2
            }
        }
        lastHostFrame = decision.orcaAppKitFrame
        let isTrackedHost = (decision.activeHost != nil)
            && !isStandaloneMode
            && decision.activeHostPID != nil
        wasHostFrontmost = isTrackedHost
        if let pid = decision.activeHostPID {
            lastActiveHostPID = pid
        } else if !isTrackedHost {
            lastActiveHostPID = nil
        }

        // Low-power adaptive polling:
        // - desktop/standalone polls gently (1000ms)
        // - fast (80ms) only while active host window is moving/resizing
        // - steady frontmost polls at 280ms; backgrounded/idle polls at 420ms
        let desiredMs: Int
        if isStandaloneMode {
            desiredMs = 1000
        } else if isTrackedHost && isEnabled && hasActivity {
            desiredMs = (now < frameMotionBurstUntil) ? 80 : 280
        } else if isTrackedHost {
            desiredMs = 320
        } else {
            desiredMs = 420
        }
        if desiredMs != currentIntervalMs {
            rescheduleTimer(intervalMs: desiredMs)
        }
    }

    private static func primaryScreenHeight(for screens: [NSScreen]) -> CGFloat {
        if let primary = screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return screens.first?.frame.height ?? 1080.0
    }

    private static func activeScreen(in screens: [NSScreen]) -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let underCursor = screens.first(where: { $0.frame.contains(mouse) }) {
            return underCursor
        }
        return NSScreen.main ?? screens.first
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(num.uint32Value)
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
