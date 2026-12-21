import AppKit
import CoreGraphics
import Darwin
import Foundation
import OrcaPetStageCore

/// Live macOS running-process inspector backed by `NSWorkspace` and `libproc` (`PROC_PIDTBSDINFO` / `proc_pidpath`).
/// Cross-checks `Info.plist` `CFBundleIdentifier` with `O_NOFOLLOW` and caches hits per `(pid, startedAtMs, executablePath)`.
final class LiveHostProcessInspector: HostProcessInspecting, @unchecked Sendable {
    private static let maxInfoPlistBytes = 262_144
    private let cacheLock = NSLock()
    private var bundleCache = InfoPlistBundleCache()

    func currentUserID() -> UInt32 {
        Darwin.getuid()
    }

    func runningCandidates() -> [HostProcessCandidate] {
        var result: [HostProcessCandidate] = []
        var alivePIDs = Set<Int32>()
        let apps = NSWorkspace.shared.runningApplications
        result.reserveCapacity(apps.count)
        alivePIDs.reserveCapacity(apps.count)
        for app in apps {
            let pid = app.processIdentifier
            if pid > 0 && !app.isTerminated {
                alivePIDs.insert(pid)
            }
            if let candidate = inspect(app: app) {
                result.append(candidate)
            }
        }
        cacheLock.lock()
        bundleCache.prune(alivePIDs: alivePIDs)
        cacheLock.unlock()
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
            cacheLock.lock()
            bundleCache.invalidate(pid: pid)
            cacheLock.unlock()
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
            let cacheKey = InfoPlistBundleCacheKey(
                pid: pid,
                startedAtMs: startedAtMs,
                executablePath: executablePath
            )
            cacheLock.lock()
            let cached = bundleCache.lookup(for: cacheKey)
            cacheLock.unlock()
            if let hit = cached {
                infoPlistBundleId = hit
            } else {
                let loaded = Self.readInfoPlistBundleIdentifier(forAppURL: appURL)
                cacheLock.lock()
                bundleCache.store(bundleId: loaded, for: cacheKey)
                cacheLock.unlock()
                infoPlistBundleId = loaded
            }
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

final class OrcaWindowTracker: @unchecked Sendable {
    static let orcaBundleID = "com.stablyai.orca"

    private struct ScreenGeometry: Equatable, Sendable {
        let frame: CGRect
        let visibleFrame: CGRect
        let safeAreaTop: CGFloat
        let displayID: CGDirectDisplayID?
    }

    private struct ScreenGeometrySnapshot: Equatable, Sendable {
        let screens: [ScreenGeometry]
        let primaryScreenHeight: CGFloat
        let activeVisibleFrame: CGRect?
        let activeDisplayID: CGDirectDisplayID?

        var visibleFrames: [CGRect] { screens.map(\.visibleFrame) }
        var fullFrames: [CGRect] { screens.map(\.frame) }

        static let fallback = ScreenGeometrySnapshot(
            screens: [],
            primaryScreenHeight: 1080.0,
            activeVisibleFrame: nil,
            activeDisplayID: nil
        )
    }

    private struct TrackerState {
        var currentIntervalMs: Int = 350
        var isEnabled: Bool = true
        var hasActiveBots: Bool = false
        var hostMode: HostMode = .hosts
        var displayMode: DisplayMode = .follow
        var currentSnapshot: Snapshot? = nil
        var customHostApps: [String] = []
        var hideInFullscreen: Bool = true
        var behaviorPolicy: StageBehaviorRuntimePolicy = .init()
        var isInteracting: Bool = false
        var interactionGraceUntil: Double = 0.0
        var wasHostFrontmost: Bool = false
        var lastActiveHostPID: Int32? = nil
        var lastHostFrame: CGRect? = nil
        var frameMotionBurstUntil: Double = 0.0
        var screenGeometry: ScreenGeometrySnapshot = .fallback
        var displayDeduper: DisplayDecisionDeduper = DisplayDecisionDeduper()
        var legacyLastEmittedDecision: WindowTrackDecision? = nil
        var legacyLastEmittedScreens: [CGRect]? = nil
        var pollGeneration: UInt64 = 0
        var isStopped: Bool = true
        var isPollRunning: Bool = false
        var hasPendingPoll: Bool = false
        var pendingPollForce: Bool = false
        var lastDecision = WindowTrackDecision(
            visible: false,
            orcaFrontmost: false,
            orcaAppKitFrame: nil,
            stageAppKitFrame: nil,
            reason: "initializing"
        )
        var lastDisplayDecision: StageDisplayDecision? = nil
        var lastScreenFrames: [CGRect] = []
        var lastFullScreenFrames: [CGRect] = []
        var fullscreenDisplayIDs: Set<CGDirectDisplayID> = []
        var isFullscreenHidden: Bool = false
    }

    var onDecision: ((WindowTrackDecision, [CGRect]) -> Void)?
    var onDisplayDecision: ((StageDisplayDecision, [CGRect]) -> Void)?

    private let processInspector: HostProcessInspecting
    private let appActivator: HostAppActivating
    private let ownPID: Int32 = ProcessInfo.processInfo.processIdentifier
    private let pollQueue = DispatchQueue(label: "com.orca-pet-stage.window-tracker.poll", qos: .utility)
    private let stateLock = NSLock()
    private var state = TrackerState()
    private var timer: DispatchSourceTimer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []

    public var lastDecision: WindowTrackDecision {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.lastDecision
    }

    public var lastDisplayDecision: StageDisplayDecision? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.lastDisplayDecision
    }

    public var lastScreenFrames: [CGRect] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.lastScreenFrames
    }

    public var lastFullScreenFrames: [CGRect] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.lastFullScreenFrames
    }

    public var fullscreenDisplayIDs: Set<CGDirectDisplayID> {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.fullscreenDisplayIDs
    }

    public var isFullscreenHidden: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.isFullscreenHidden
    }

    init(
        processInspector: HostProcessInspecting = LiveHostProcessInspector(),
        appActivator: HostAppActivating = LiveHostAppActivator()
    ) {
        self.processInspector = processInspector
        self.appActivator = appActivator
    }

    deinit {
        timer?.cancel()
        timer = nil
    }

    static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    func isFullscreen(on screen: NSScreen?) -> Bool {
        let (ids, hidden): (Set<CGDirectDisplayID>, Bool) = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return (state.fullscreenDisplayIDs, state.isFullscreenHidden)
        }()
        guard !ids.isEmpty else { return false }
        guard let screen else { return hidden }
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return false
        }
        return ids.contains(CGDirectDisplayID(num.uint32Value))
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
                self?.refreshScreenGeometryIfOnMain()
                self?.schedulePoll(force: false)
            }
            workspaceObservers.append(obs)
        }

        // Recover anchored/docked pets immediately when external displays are connected or disconnected
        let screenObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshScreenGeometryIfOnMain()
            self?.schedulePoll(force: false)
        }
        appObservers.append(screenObs)

        stateLock.lock()
        state.isStopped = false
        state.pollGeneration &+= 1
        state.displayDeduper.reset()
        state.legacyLastEmittedDecision = nil
        state.legacyLastEmittedScreens = nil
        stateLock.unlock()

        refreshScreenGeometryIfOnMain()
        rescheduleTimer(intervalMs: 250)
        schedulePoll(force: true)
    }

    func stop() {
        stateLock.lock()
        state.isStopped = true
        state.pollGeneration &+= 1
        state.hasPendingPoll = false
        state.pendingPollForce = false
        state.displayDeduper.reset()
        state.legacyLastEmittedDecision = nil
        state.legacyLastEmittedScreens = nil
        let activeTimer = timer
        timer = nil
        stateLock.unlock()

        activeTimer?.cancel()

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
        stateLock.lock()
        let nextDisplayMode: DisplayMode
        let nextMode: HostMode
        if let displayMode {
            nextDisplayMode = displayMode
            nextMode = displayMode.defaultHostMode
        } else if let hostMode {
            nextMode = hostMode
            nextDisplayMode = hostMode.displayMode
        } else {
            nextMode = state.hostMode
            nextDisplayMode = state.displayMode
        }
        let nextCustom = customHostApps ?? state.customHostApps
        let nextHideFS = hideInFullscreen ?? state.hideInFullscreen
        let changed = (state.isEnabled != enabled)
            || (state.hasActiveBots != hasActiveBots)
            || (state.hostMode != nextMode)
            || (state.displayMode != nextDisplayMode)
            || (state.customHostApps != nextCustom)
            || (state.hideInFullscreen != nextHideFS)
        state.isEnabled = enabled
        state.hasActiveBots = hasActiveBots
        state.hostMode = nextMode
        state.displayMode = nextDisplayMode
        state.customHostApps = nextCustom
        state.hideInFullscreen = nextHideFS
        stateLock.unlock()

        if changed {
            refreshScreenGeometryIfOnMain()
            schedulePoll(force: false)
        }
    }

    func updateSnapshot(
        _ snapshot: Snapshot?,
        displayMode: DisplayMode? = nil,
        enabled: Bool? = nil,
        customHostApps: [String]? = nil,
        hideInFullscreen: Bool? = nil,
        behaviorPolicy: StageBehaviorRuntimePolicy? = nil,
        pollImmediately: Bool = true
    ) {
        stateLock.lock()
        let nextDisplay = displayMode ?? state.displayMode
        let nextEnabled = enabled ?? state.isEnabled
        let nextCustom = customHostApps ?? state.customHostApps
        let nextHideFS = hideInFullscreen ?? state.hideInFullscreen
        let nextPolicy = behaviorPolicy ?? state.behaviorPolicy
        let changed = (state.currentSnapshot != snapshot)
            || (state.displayMode != nextDisplay)
            || (state.isEnabled != nextEnabled)
            || (state.customHostApps != nextCustom)
            || (state.hideInFullscreen != nextHideFS)
            || (state.behaviorPolicy != nextPolicy)
        state.currentSnapshot = snapshot
        state.displayMode = nextDisplay
        state.hostMode = nextDisplay.defaultHostMode
        state.isEnabled = nextEnabled
        state.customHostApps = nextCustom
        state.hideInFullscreen = nextHideFS
        state.behaviorPolicy = nextPolicy
        if let snapshot {
            state.hasActiveBots = snapshot.totalActiveSessions > 0
                || !snapshot.activeInteractions.isEmpty
                || snapshot.harnesses.contains { $0.urgency.isActive || $0.pinnedAlwaysVisible }
        }
        stateLock.unlock()

        if changed && pollImmediately {
            refreshScreenGeometryIfOnMain()
            schedulePoll(force: false)
        }
    }

    /// Evaluates `snapshot` live against current AppKit screens, lock state, fullscreen state, and verified processes.
    func evaluateDisplay(
        snapshot: Snapshot,
        displayMode: DisplayMode? = nil,
        customHostApps: [String]? = nil,
        behaviorPolicy: StageBehaviorRuntimePolicy? = nil
    ) -> StageDisplayDecision {
        let now = Date().timeIntervalSince1970
        let geometry = Thread.isMainThread ? captureScreenGeometrySnapshot() : currentScreenGeometrySnapshot()

        stateLock.lock()
        if Thread.isMainThread {
            state.screenGeometry = geometry
            state.lastScreenFrames = geometry.visibleFrames
            state.lastFullScreenFrames = geometry.fullFrames
        }
        let mode = displayMode ?? state.displayMode
        let effectiveCustom = customHostApps ?? state.customHostApps
        let effectivePolicy = behaviorPolicy ?? state.behaviorPolicy
        let enabled = state.isEnabled
        let hideFS = state.hideInFullscreen
        let effectiveInteracting = state.isInteracting || (now < state.interactionGraceUntil)
        let wasHostFrontmost = state.wasHostFrontmost
        let lastActiveHostPID = state.lastActiveHostPID
        stateLock.unlock()

        let frontCandidate = processInspector.frontmostCandidate()
        let running = processInspector.runningCandidates()
        let locked = Self.isScreenLocked()
        let needSnapshots = enabled && !locked && (mode == .follow || hideFS)
        let snapshots = needSnapshots ? fetchWindowSnapshots() : []
        let fsIDs = hideFS && enabled && !locked
            ? computeFullscreenDisplayIDs(
                screens: geometry.screens,
                frontPID: frontCandidate?.pid,
                frontBundleId: frontCandidate?.infoPlistBundleId ?? frontCandidate?.bundleId,
                snapshots: snapshots,
                primaryScreenHeight: geometry.primaryScreenHeight,
                customHostApps: effectiveCustom
            )
            : []
        let isActiveFullscreen = geometry.activeDisplayID.map { fsIDs.contains($0) } ?? !fsIDs.isEmpty

        let context = StageDisplayContext(
            displayMode: mode,
            enabled: enabled,
            frontmost: frontCandidate,
            runningCandidates: running,
            windows: snapshots,
            ownPID: ownPID,
            currentUID: processInspector.currentUserID(),
            primaryScreenHeight: geometry.primaryScreenHeight,
            activeScreenVisibleFrame: geometry.activeVisibleFrame,
            isScreenLocked: locked,
            isFullscreenOccluded: isActiveFullscreen,
            customHostApps: effectiveCustom,
            isInteracting: effectiveInteracting,
            wasHostFrontmost: wasHostFrontmost,
            previousActiveHostPID: lastActiveHostPID,
            keepVisibleWhileWorkingEntityIds: effectivePolicy.keepVisibleWhileWorkingEntityIds(in: snapshot),
            maxVisiblePets: effectivePolicy.maxVisiblePets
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
        stateLock.lock()
        if active {
            state.isInteracting = true
            state.interactionGraceUntil = max(state.interactionGraceUntil, now + graceSec)
        } else {
            state.isInteracting = false
            state.interactionGraceUntil = now + graceSec
        }
        stateLock.unlock()
    }

    /// Triggers an asynchronous background poll (coalescing rapid bursts) on `pollQueue`.
    /// Only delivers callbacks on `.main` when `DisplayDecisionDeduper` detects a material change (or `force` is true).
    func pollNow(force: Bool = false) {
        refreshScreenGeometryIfOnMain()
        schedulePoll(force: force)
    }

    private func schedulePoll(force: Bool) {
        stateLock.lock()
        if state.isStopped {
            stateLock.unlock()
            return
        }
        if state.isPollRunning {
            state.hasPendingPoll = true
            state.pendingPollForce = state.pendingPollForce || force
            stateLock.unlock()
            return
        }
        state.isPollRunning = true
        stateLock.unlock()

        pollQueue.async { [weak self] in
            self?.drainPollLoop(initialForce: force)
        }
    }

    private func drainPollLoop(initialForce: Bool) {
        var nextForce = initialForce
        while true {
            performBackgroundPoll(force: nextForce)
            stateLock.lock()
            if state.isStopped || !state.hasPendingPoll {
                state.hasPendingPoll = false
                state.pendingPollForce = false
                state.isPollRunning = false
                stateLock.unlock()
                return
            }
            nextForce = state.pendingPollForce
            state.hasPendingPoll = false
            state.pendingPollForce = false
            stateLock.unlock()
        }
    }

    private func performBackgroundPoll(force: Bool) {
        let now = Date().timeIntervalSince1970

        stateLock.lock()
        if state.isStopped {
            stateLock.unlock()
            return
        }
        let generation = state.pollGeneration
        let geometry = state.screenGeometry
        let snapshot = state.currentSnapshot
        let isEnabled = state.isEnabled
        let hasActiveBots = state.hasActiveBots
        let displayMode = state.displayMode
        let hostMode = state.hostMode
        let customHostApps = state.customHostApps
        let hideInFullscreen = state.hideInFullscreen
        let behaviorPolicy = state.behaviorPolicy
        let effectiveInteracting = state.isInteracting || (now < state.interactionGraceUntil)
        let wasHostFrontmost = state.wasHostFrontmost
        let lastActiveHostPID = state.lastActiveHostPID
        stateLock.unlock()

        let visibleFrames = geometry.visibleFrames
        let fullFrames = geometry.fullFrames

        // v0.5.0 Snapshot-driven path when a snapshot is attached.
        if let snapshot {
            let locked = Self.isScreenLocked()
            let frontCandidate = processInspector.frontmostCandidate()
            let running = processInspector.runningCandidates()
            let needSnapshots = isEnabled && !locked && (displayMode == .follow || hideInFullscreen)
            let snapshots = needSnapshots ? fetchWindowSnapshots() : []
            let nextFullscreenDisplayIDs = (hideInFullscreen && isEnabled && !locked)
                ? computeFullscreenDisplayIDs(
                    screens: geometry.screens,
                    frontPID: frontCandidate?.pid,
                    frontBundleId: frontCandidate?.infoPlistBundleId ?? frontCandidate?.bundleId,
                    snapshots: snapshots,
                    primaryScreenHeight: geometry.primaryScreenHeight,
                    customHostApps: customHostApps
                )
                : []

            let isActiveFullscreen = geometry.activeDisplayID.map { nextFullscreenDisplayIDs.contains($0) }
                ?? !nextFullscreenDisplayIDs.isEmpty
            let context = StageDisplayContext(
                displayMode: displayMode,
                enabled: isEnabled,
                frontmost: frontCandidate,
                runningCandidates: running,
                windows: snapshots,
                ownPID: ownPID,
                currentUID: processInspector.currentUserID(),
                primaryScreenHeight: geometry.primaryScreenHeight,
                activeScreenVisibleFrame: geometry.activeVisibleFrame,
                isScreenLocked: locked,
                isFullscreenOccluded: isActiveFullscreen,
                customHostApps: customHostApps,
                isInteracting: effectiveInteracting,
                wasHostFrontmost: wasHostFrontmost,
                previousActiveHostPID: lastActiveHostPID,
                keepVisibleWhileWorkingEntityIds: behaviorPolicy.keepVisibleWhileWorkingEntityIds(in: snapshot),
                maxVisiblePets: behaviorPolicy.maxVisiblePets
            )
            let displayDecision = WindowTrackerCore.evaluateDisplay(snapshot: snapshot, context: context)
            let decision = displayDecision.windowDecision

            let nextIntervalMs: Int?
            let shouldEmit: Bool
            stateLock.lock()
            guard !state.isStopped, state.pollGeneration == generation else {
                stateLock.unlock()
                return
            }
            state.lastScreenFrames = visibleFrames
            state.lastFullScreenFrames = fullFrames
            state.fullscreenDisplayIDs = nextFullscreenDisplayIDs
            state.isFullscreenHidden = !nextFullscreenDisplayIDs.isEmpty
            state.lastDisplayDecision = displayDecision
            state.lastDecision = decision
            nextIntervalMs = updateTrackingMotionLocked(
                now: now,
                decision: decision,
                isStandaloneMode: (displayMode == .desktop),
                hasActivity: displayDecision.visible
            )
            shouldEmit = state.displayDeduper.shouldEmit(
                decision: displayDecision,
                screenFrames: visibleFrames,
                fullscreenDisplayIDs: nextFullscreenDisplayIDs,
                force: force
            )
            stateLock.unlock()

            if let nextIntervalMs {
                rescheduleTimer(intervalMs: nextIntervalMs)
            }
            if shouldEmit {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.stateLock.lock()
                    let stillValid = !self.state.isStopped && self.state.pollGeneration == generation
                    self.stateLock.unlock()
                    guard stillValid else { return }
                    self.onDisplayDecision?(displayDecision, visibleFrames)
                    self.onDecision?(decision, visibleFrames)
                }
            }
            return
        }

        // Legacy path preserved for callers without a Snapshot attached.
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
                screens: geometry.screens,
                frontPID: frontPID,
                frontBundleId: frontApp?.bundleIdentifier,
                snapshots: snapshots,
                primaryScreenHeight: geometry.primaryScreenHeight,
                customHostApps: customHostApps
            )
            : []

        let decision = WindowTrackerCore.evaluateHost(
            windows: snapshots,
            hostMode: hostMode,
            matchedHosts: matchedHosts,
            customHostApps: customHostApps,
            frontmostPID: frontPID,
            ownPID: ownPID,
            enabled: isEnabled,
            hasActiveBots: hasActiveBots,
            primaryScreenHeight: geometry.primaryScreenHeight,
            activeScreenVisibleFrame: geometry.activeVisibleFrame,
            isInteracting: effectiveInteracting,
            wasHostFrontmost: wasHostFrontmost,
            previousActiveHostPID: lastActiveHostPID
        )

        let roundedScreens = visibleFrames.map {
            CGRect(
                x: $0.origin.x.rounded(),
                y: $0.origin.y.rounded(),
                width: $0.size.width.rounded(),
                height: $0.size.height.rounded()
            )
        }
        let nextIntervalMs: Int?
        let shouldEmit: Bool
        stateLock.lock()
        guard !state.isStopped, state.pollGeneration == generation else {
            stateLock.unlock()
            return
        }
        state.lastScreenFrames = visibleFrames
        state.lastFullScreenFrames = fullFrames
        state.fullscreenDisplayIDs = nextFullscreenDisplayIDs
        state.isFullscreenHidden = !nextFullscreenDisplayIDs.isEmpty
        state.lastDisplayDecision = nil
        state.lastDecision = decision
        nextIntervalMs = updateTrackingMotionLocked(
            now: now,
            decision: decision,
            isStandaloneMode: (hostMode == .standalone),
            hasActivity: hasActiveBots
        )
        let unchanged = !force
            && state.legacyLastEmittedDecision == decision
            && state.legacyLastEmittedScreens == roundedScreens
        shouldEmit = !unchanged
        if shouldEmit {
            state.legacyLastEmittedDecision = decision
            state.legacyLastEmittedScreens = roundedScreens
        }
        stateLock.unlock()

        if let nextIntervalMs {
            rescheduleTimer(intervalMs: nextIntervalMs)
        }
        if shouldEmit {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let stillValid = !self.state.isStopped && self.state.pollGeneration == generation
                self.stateLock.unlock()
                guard stillValid else { return }
                self.onDecision?(decision, visibleFrames)
            }
        }
    }

    private func computeFullscreenDisplayIDs(
        screens: [ScreenGeometry],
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
                safeAreaTop: screen.safeAreaTop,
                dockHasFullOverlay: dockHasFullOverlay,
                allowedHostBundleIds: allowedBundles
            ) {
                if let displayID = screen.displayID {
                    nextFullscreenDisplayIDs.insert(displayID)
                }
            }
        }
        return nextFullscreenDisplayIDs
    }

    private func updateTrackingMotionLocked(
        now: Double,
        decision: WindowTrackDecision,
        isStandaloneMode: Bool,
        hasActivity: Bool
    ) -> Int? {
        if let nextFrame = decision.orcaAppKitFrame, let prevFrame = state.lastHostFrame {
            if abs(nextFrame.minX - prevFrame.minX) >= 1.0
                || abs(nextFrame.minY - prevFrame.minY) >= 1.0
                || abs(nextFrame.width - prevFrame.width) >= 1.0
                || abs(nextFrame.height - prevFrame.height) >= 1.0 {
                state.frameMotionBurstUntil = now + 1.2
            }
        }
        state.lastHostFrame = decision.orcaAppKitFrame
        let isTrackedHost = (decision.activeHost != nil)
            && !isStandaloneMode
            && decision.activeHostPID != nil
        state.wasHostFrontmost = isTrackedHost
        if let pid = decision.activeHostPID {
            state.lastActiveHostPID = pid
        } else if !isTrackedHost {
            state.lastActiveHostPID = nil
        }

        // Low-power adaptive polling:
        // - desktop/standalone polls gently (1000ms)
        // - fast (80ms) only while active host window is moving/resizing
        // - steady frontmost polls at 280ms; backgrounded/idle polls at 420ms
        let desiredMs: Int
        if isStandaloneMode {
            desiredMs = 1000
        } else if isTrackedHost && state.isEnabled && hasActivity {
            desiredMs = (now < state.frameMotionBurstUntil) ? 80 : 280
        } else if isTrackedHost {
            desiredMs = 320
        } else {
            desiredMs = 420
        }
        if desiredMs != state.currentIntervalMs {
            return desiredMs
        }
        return nil
    }

    private func currentScreenGeometrySnapshot() -> ScreenGeometrySnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.screenGeometry
    }

    private func refreshScreenGeometryIfOnMain() {
        guard Thread.isMainThread else { return }
        let snapshot = captureScreenGeometrySnapshot()
        stateLock.lock()
        state.screenGeometry = snapshot
        state.lastScreenFrames = snapshot.visibleFrames
        state.lastFullScreenFrames = snapshot.fullFrames
        stateLock.unlock()
    }

    private func captureScreenGeometrySnapshot() -> ScreenGeometrySnapshot {
        let screens = NSScreen.screens
        let geometries = screens.map { screen -> ScreenGeometry in
            let safeTop: CGFloat = {
                if #available(macOS 12.0, *) {
                    return screen.safeAreaInsets.top
                }
                return 0.0
            }()
            return ScreenGeometry(
                frame: screen.frame,
                visibleFrame: screen.visibleFrame,
                safeAreaTop: safeTop,
                displayID: Self.displayID(for: screen)
            )
        }
        let primaryScreenHeight = Self.primaryScreenHeight(for: screens)
        let activeScreen = Self.activeScreen(in: screens)
        return ScreenGeometrySnapshot(
            screens: geometries,
            primaryScreenHeight: primaryScreenHeight,
            activeVisibleFrame: activeScreen?.visibleFrame,
            activeDisplayID: activeScreen.flatMap { Self.displayID(for: $0) }
        )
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
        let nextTimer = DispatchSource.makeTimerSource(queue: pollQueue)
        nextTimer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(40, intervalMs / 5))
        )
        nextTimer.setEventHandler { [weak self] in
            self?.schedulePoll(force: false)
        }

        stateLock.lock()
        guard !state.isStopped else {
            stateLock.unlock()
            nextTimer.cancel()
            return
        }
        state.currentIntervalMs = intervalMs
        let oldTimer = timer
        timer = nextTimer
        stateLock.unlock()

        oldTimer?.cancel()
        nextTimer.resume()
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
