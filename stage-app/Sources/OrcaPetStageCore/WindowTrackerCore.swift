import CoreGraphics
import Foundation

public struct CGWindowSnapshot: Equatable, Sendable {
    public let ownerName: String
    public let ownerPID: Int32
    public let layer: Int
    public let alpha: Double
    public let cgBounds: CGRect
    public let windowNumber: Int

    public init(
        ownerName: String,
        ownerPID: Int32,
        layer: Int,
        alpha: Double,
        cgBounds: CGRect,
        windowNumber: Int = 0
    ) {
        self.ownerName = ownerName
        self.ownerPID = ownerPID
        self.layer = layer
        self.alpha = alpha
        self.cgBounds = cgBounds
        self.windowNumber = windowNumber
    }
}

public struct WindowTrackDecision: Equatable, Sendable {
    public let visible: Bool
    public let orcaFrontmost: Bool
    public let orcaAppKitFrame: CGRect?
    public let stageAppKitFrame: CGRect?
    public let reason: String

    public init(
        visible: Bool,
        orcaFrontmost: Bool,
        orcaAppKitFrame: CGRect?,
        stageAppKitFrame: CGRect?,
        reason: String
    ) {
        self.visible = visible
        self.orcaFrontmost = orcaFrontmost
        self.orcaAppKitFrame = orcaAppKitFrame
        self.stageAppKitFrame = stageAppKitFrame
        self.reason = reason
    }
}

public enum WindowTrackerCore {
    public static let minOrcaWidth: CGFloat = 360.0
    public static let minOrcaHeight: CGFloat = 240.0
    public static let defaultStageHeight: CGFloat = 240.0
    public static let defaultBottomInset: CGFloat = 3.0

    /// Converts CoreGraphics global coordinates (top-left of primary display) to AppKit screen coordinates (bottom-left of primary display).
    public static func convertCGToAppKit(cgRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: cgRect.origin.x,
            y: primaryScreenHeight - (cgRect.origin.y + cgRect.size.height),
            width: cgRect.size.width,
            height: cgRect.size.height
        )
    }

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
        var bestOrcaIndex: Int?
        var bestOrcaWindow: CGWindowSnapshot?
        var bestArea: CGFloat = 0

        for (idx, w) in windows.enumerated() {
            guard w.layer == 0, w.alpha > 0.01 else { continue }
            guard w.cgBounds.width >= minOrcaWidth, w.cgBounds.height >= minOrcaHeight else { continue }
            let matchesPID = (orcaPID != nil && w.ownerPID == orcaPID)
            let matchesName = (w.ownerName == "Orca")
            guard matchesPID || matchesName else { continue }
            let area = w.cgBounds.width * w.cgBounds.height
            if area > bestArea {
                bestArea = area
                bestOrcaIndex = idx
                bestOrcaWindow = w
            }
        }

        let resolvedOrcaPID = orcaPID ?? bestOrcaWindow?.ownerPID
        let directlyFrontmost = (resolvedOrcaPID != nil && frontmostPID == resolvedOrcaPID)
        let ownAppFrontmost = (frontmostPID != nil && frontmostPID == ownPID)
        // Guard against false hiding during pet hover, drag, or right-click NSMenu tracking
        let isFrontmost = directlyFrontmost
            || (ownAppFrontmost && (isInteracting || wasOrcaFrontmost))
            || (isInteracting && wasOrcaFrontmost)

        guard let orcaWindow = bestOrcaWindow, let orcaIdx = bestOrcaIndex else {
            return WindowTrackDecision(
                visible: false,
                orcaFrontmost: isFrontmost,
                orcaAppKitFrame: nil,
                stageAppKitFrame: nil,
                reason: "orca_window_not_visible"
            )
        }

        let orcaAppKit = convertCGToAppKit(cgRect: orcaWindow.cgBounds, primaryScreenHeight: primaryScreenHeight)
        let clampedStageHeight = min(stageHeight, max(120.0, orcaAppKit.height))
        let stageAppKit = CGRect(
            x: orcaAppKit.minX.rounded(),
            y: (orcaAppKit.minY + bottomInset).rounded(),
            width: orcaAppKit.width.rounded(),
            height: clampedStageHeight.rounded()
        )

        if !enabled {
            return WindowTrackDecision(
                visible: false,
                orcaFrontmost: isFrontmost,
                orcaAppKitFrame: orcaAppKit,
                stageAppKitFrame: stageAppKit,
                reason: "disabled"
            )
        }

        if !isFrontmost {
            return WindowTrackDecision(
                visible: false,
                orcaFrontmost: false,
                orcaAppKitFrame: orcaAppKit,
                stageAppKitFrame: stageAppKit,
                reason: "orca_not_frontmost"
            )
        }

        if !hasActiveBots {
            return WindowTrackDecision(
                visible: false,
                orcaFrontmost: true,
                orcaAppKitFrame: orcaAppKit,
                stageAppKitFrame: stageAppKit,
                reason: "stage_idle"
            )
        }

        // Skip occlusion check while actively dragging or showing a pet context menu
        if !isInteracting {
            let bottomStripCG = CGRect(
                x: orcaWindow.cgBounds.minX,
                y: orcaWindow.cgBounds.maxY - min(120.0, orcaWindow.cgBounds.height),
                width: orcaWindow.cgBounds.width,
                height: min(120.0, orcaWindow.cgBounds.height)
            )
            let stripArea = max(1.0, bottomStripCG.width * bottomStripCG.height)

            for idx in 0..<orcaIdx {
                let other = windows[idx]
                guard other.layer == 0, other.alpha > 0.05 else { continue }
                if other.ownerPID == resolvedOrcaPID || other.ownerPID == ownPID { continue }
                let overlap = bottomStripCG.intersection(other.cgBounds)
                if !overlap.isNull && !overlap.isEmpty {
                    let ratio = (overlap.width * overlap.height) / stripArea
                    if ratio >= 0.45 {
                        return WindowTrackDecision(
                            visible: false,
                            orcaFrontmost: true,
                            orcaAppKitFrame: orcaAppKit,
                            stageAppKitFrame: stageAppKit,
                            reason: "occluded_by_\(other.ownerName)"
                        )
                    }
                }
            }
        }

        return WindowTrackDecision(
            visible: true,
            orcaFrontmost: true,
            orcaAppKitFrame: orcaAppKit,
            stageAppKitFrame: stageAppKit,
            reason: "ok"
        )
    }
}
