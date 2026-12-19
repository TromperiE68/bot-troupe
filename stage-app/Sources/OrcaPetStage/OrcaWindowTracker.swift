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
    private var isInteracting: Bool = false
    private var interactionGraceUntil: Double = 0.0
    private var wasOrcaFrontmost: Bool = false
    private var lastOrcaFrame: CGRect?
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

    func updateInputs(enabled: Bool, hasActiveBots: Bool) {
        let changed = (self.isEnabled != enabled) || (self.hasActiveBots != hasActiveBots)
        self.isEnabled = enabled
        self.hasActiveBots = hasActiveBots
        if changed {
            pollNow()
        }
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
        let orcaApp = NSWorkspace.shared.runningApplications.first { app in
            app.bundleIdentifier == Self.orcaBundleID
        }
        let orcaPID = orcaApp?.processIdentifier
        let orcaHidden = orcaApp?.isHidden ?? false

        let screens = NSScreen.screens
        let visibleFrames = screens.map { $0.visibleFrame }
        lastScreenFrames = visibleFrames

        let primaryScreenHeight: CGFloat = {
            if let primary = screens.first(where: { $0.frame.origin == .zero }) {
                return primary.frame.height
            }
            return screens.first?.frame.height ?? 1080.0
        }()

        let effectiveInteracting = isInteracting || (now < interactionGraceUntil)
        let snapshots: [CGWindowSnapshot] = orcaHidden ? [] : fetchWindowSnapshots()
        let decision = WindowTrackerCore.evaluate(
            windows: snapshots,
            orcaPID: orcaPID,
            frontmostPID: frontPID,
            ownPID: ownPID,
            enabled: isEnabled,
            hasActiveBots: hasActiveBots,
            primaryScreenHeight: primaryScreenHeight,
            isInteracting: effectiveInteracting,
            wasOrcaFrontmost: wasOrcaFrontmost
        )

        if let nextFrame = decision.orcaAppKitFrame, let prevFrame = lastOrcaFrame {
            if abs(nextFrame.minX - prevFrame.minX) >= 1.0
                || abs(nextFrame.minY - prevFrame.minY) >= 1.0
                || abs(nextFrame.width - prevFrame.width) >= 1.0
                || abs(nextFrame.height - prevFrame.height) >= 1.0 {
                frameMotionBurstUntil = now + 1.2
            }
        }
        lastOrcaFrame = decision.orcaAppKitFrame
        wasOrcaFrontmost = decision.orcaFrontmost
        lastDecision = decision

        // Low-power adaptive polling: fast (80ms) only while Orca window is actively moving/resizing;
        // steady frontmost polls at 280ms; backgrounded/idle polls at 400ms.
        let desiredMs: Int
        if decision.orcaFrontmost && isEnabled && hasActiveBots {
            if now < frameMotionBurstUntil {
                desiredMs = 80
            } else {
                desiredMs = 280
            }
        } else if decision.orcaFrontmost {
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
