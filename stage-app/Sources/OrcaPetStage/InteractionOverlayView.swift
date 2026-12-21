import AppKit
import CoreGraphics
import Foundation

/// Visual representation of an active cross-bot interaction arc in global screen coordinates.
public struct InteractionVisualLink: Equatable, Sendable {
    public let id: String
    public let fromPoint: CGPoint
    public let toPoint: CGPoint
    public let kindRaw: String
    public let progress: CGFloat
    public let summary: String?
    public let phaseProgress: CGFloat
    public let senderBurst: CGFloat
    public let receiverBurst: CGFloat
    public let reduceMotion: Bool

    public init(
        id: String,
        fromPoint: CGPoint,
        toPoint: CGPoint,
        kindRaw: String,
        progress: CGFloat,
        summary: String? = nil,
        phaseProgress: CGFloat? = nil,
        senderBurst: CGFloat = 0.0,
        receiverBurst: CGFloat = 0.0,
        reduceMotion: Bool = false
    ) {
        self.id = id
        self.fromPoint = fromPoint
        self.toPoint = toPoint
        self.kindRaw = kindRaw
        let clamped = min(max(progress, 0.0), 1.0)
        self.progress = clamped
        self.summary = summary
        self.phaseProgress = min(max(phaseProgress ?? clamped, 0.0), 1.0)
        self.senderBurst = min(max(senderBurst, 0.0), 1.0)
        self.receiverBurst = min(max(receiverBurst, 0.0), 1.0)
        self.reduceMotion = reduceMotion
    }
}

/// Transparent click-through view rendering pixel dashed arcs and flying 16-bit interaction tokens.
public final class InteractionOverlayView: NSView {
    private enum VisualKind {
        case handoff
        case dispatch
        case question
        case reply
        case workerDone
        case collab

        init(raw: String) {
            let normalized = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
            switch normalized {
            case "dispatch", "delegate":
                self = .dispatch
            case "question", "ask":
                self = .question
            case "reply", "answer":
                self = .reply
            case "worker_done", "done":
                self = .workerDone
            case "collab":
                self = .collab
            case "handoff", "handover":
                self = .handoff
            default:
                self = .handoff
            }
        }
    }

    private struct RGB {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat

        init(_ hex: UInt32) {
            self.r = CGFloat((hex >> 16) & 0xFF) / 255.0
            self.g = CGFloat((hex >> 8) & 0xFF) / 255.0
            self.b = CGFloat(hex & 0xFF) / 255.0
        }

        func cgColor(alpha: CGFloat = 1.0) -> CGColor {
            CGColor(srgbRed: r, green: g, blue: b, alpha: alpha)
        }
    }

    private let px: CGFloat = 2.0
    private var links: [InteractionVisualLink] = []
    private var screenOrigin: CGPoint = .zero
    private var darkMode: Bool = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isOpaque: Bool { false }
    public override var isFlipped: Bool { false }

    public func update(links: [InteractionVisualLink], origin: CGPoint = .zero, darkMode: Bool) {
        self.links = links
        self.screenOrigin = origin
        self.darkMode = darkMode
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        guard !links.isEmpty else { return }

        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)

        for link in links {
            drawLink(link, in: ctx)
        }
    }

    private func drawLink(_ link: InteractionVisualLink, in ctx: CGContext) {
        let progress = min(max(link.phaseProgress, 0.0), 1.0)
        let from = CGPoint(x: link.fromPoint.x - screenOrigin.x, y: link.fromPoint.y - screenOrigin.y)
        let to = CGPoint(x: link.toPoint.x - screenOrigin.x, y: link.toPoint.y - screenOrigin.y)
        let kind = VisualKind(raw: link.kindRaw)

        let dx = to.x - from.x
        let dy = to.y - from.y
        let dist = hypot(dx, dy)
        let arcHeight = min(max(dist * 0.22, 24.0), 96.0)
        let control = CGPoint(x: (from.x + to.x) * 0.5, y: max(from.y, to.y) + arcHeight)

        let envelopeAlpha = link.reduceMotion ? 0.90 : fadeEnvelope(for: progress)
        guard envelopeAlpha > 0.01 else { return }

        if kind == .collab {
            drawCollabSparkles(from: from, control: control, to: to, progress: link.reduceMotion ? 0.5 : progress, alpha: envelopeAlpha, in: ctx)
            return
        }

        let arcColor: RGB = {
            switch kind {
            case .handoff: return darkMode ? RGB(0xF6C945) : RGB(0xC98B14)
            case .dispatch: return darkMode ? RGB(0x7DA3F5) : RGB(0x4569B8)
            case .question: return darkMode ? RGB(0x6ED4F5) : RGB(0x1E87B5)
            case .reply: return darkMode ? RGB(0x6BE099) : RGB(0x289E5C)
            case .workerDone: return darkMode ? RGB(0xF6C945) : RGB(0x34A866)
            case .collab: return darkMode ? RGB(0xB8A6F5) : RGB(0x7664B5)
            }
        }()

        // Dashed pixel arc flowing gently along progress (static under reduceMotion).
        let dotCount = max(8, min(32, Int((dist / 16.0).rounded())))
        let phaseShift: CGFloat = link.reduceMotion ? 0.0 : progress * 0.35
        for i in 0...dotCount {
            let baseT = CGFloat(i) / CGFloat(dotCount)
            let t = (baseT + phaseShift).truncatingRemainder(dividingBy: 1.0)
            guard (i % 2 == 0) else { continue }
            let pt = quadBezier(from: from, control: control, to: to, t: t)
            let edgeFade = sin(t * .pi)
            let dotAlpha = envelopeAlpha * (0.20 + 0.45 * edgeFade)
            let size = (i % 4 == 0) ? (px * 2.0) : px
            fillPixelRect(in: ctx, center: pt, width: size, height: size, color: arcColor, alpha: dotAlpha)
        }

        // Smooth ease-in-out travel along the arc (pinned at midpoint when reduceMotion == true).
        let easedT: CGFloat = link.reduceMotion ? 0.5 : easeInOutCubic(progress)
        let currentPt = quadBezier(from: from, control: control, to: to, t: easedT)

        if !link.reduceMotion {
            let trailSteps = (kind == .dispatch) ? 4 : 2
            for step in 1...trailSteps {
                let trailT = max(0.0, easedT - CGFloat(step) * (kind == .dispatch ? 0.045 : 0.05))
                let trailPt = quadBezier(from: from, control: control, to: to, t: trailT)
                let trailAlpha = envelopeAlpha * max(0.14, 0.62 - CGFloat(step) * 0.14)
                let trailSize = (kind == .dispatch && step == 1) ? (px * 2.0) : (px * 1.5)
                fillPixelRect(in: ctx, center: trailPt, width: trailSize, height: trailSize, color: arcColor, alpha: trailAlpha)
            }
            if link.senderBurst > 0.02 {
                drawBurstRing(center: from, strength: link.senderBurst, color: arcColor, isArrival: false, alpha: envelopeAlpha, in: ctx)
            }
            if link.receiverBurst > 0.02 {
                drawBurstRing(center: to, strength: link.receiverBurst, color: arcColor, isArrival: true, alpha: envelopeAlpha, in: ctx)
            }
        }

        switch kind {
        case .handoff:
            drawEnvelopeToken(center: currentPt, waxColor: RGB(0xE89B1E), alpha: envelopeAlpha, in: ctx)
        case .dispatch:
            drawEnvelopeToken(center: currentPt, waxColor: RGB(0x4D78D6), alpha: envelopeAlpha, in: ctx)
        case .question:
            if !link.reduceMotion {
                let pulse = 0.25 + 0.35 * abs(sin(progress * .pi * 4.0))
                fillPixelRect(in: ctx, center: currentPt, width: px * 11, height: px * 13, color: RGB(0x6ED4F5), alpha: envelopeAlpha * pulse * 0.45)
            }
            drawQuestionToken(center: currentPt, alpha: envelopeAlpha, in: ctx)
        case .reply:
            drawCheckToken(center: currentPt, alpha: envelopeAlpha, in: ctx)
            if !link.reduceMotion && progress > 0.65 {
                drawCrossStar(center: CGPoint(x: currentPt.x + 12.0, y: currentPt.y + 8.0), armLength: 1, color: RGB(0x7AEBA6), alpha: envelopeAlpha * 0.85, in: ctx)
            }
        case .workerDone:
            drawMedalToken(center: currentPt, alpha: envelopeAlpha, in: ctx)
            if !link.reduceMotion {
                let arm = (sin(progress * .pi * 3.0) > 0.0) ? 2 : 1
                drawCrossStar(center: CGPoint(x: currentPt.x - 14.0, y: currentPt.y + 10.0), armLength: arm, color: RGB(0xF6D96B), alpha: envelopeAlpha * 0.9, in: ctx)
                drawCrossStar(center: CGPoint(x: currentPt.x + 14.0, y: currentPt.y + 8.0), armLength: 1, color: RGB(0x7AEBA6), alpha: envelopeAlpha * 0.9, in: ctx)
            }
        case .collab:
            break
        }
    }

    private func drawBurstRing(
        center: CGPoint,
        strength: CGFloat,
        color: RGB,
        isArrival: Bool,
        alpha: CGFloat,
        in ctx: CGContext
    ) {
        let spread = (isArrival ? 12.0 : 8.0) + (1.0 - strength) * (isArrival ? 18.0 : 12.0)
        let burstAlpha = alpha * strength * 0.9
        let angles: [CGFloat] = isArrival ? [0.25, 0.75, 1.25, 1.75] : [0.0, 0.5, 1.0, 1.5]
        for a in angles {
            let rad = a * .pi
            let pt = CGPoint(x: center.x + cos(rad) * spread, y: center.y + sin(rad) * spread)
            if isArrival {
                drawCrossStar(center: pt, armLength: 1, color: color, alpha: burstAlpha, in: ctx)
            } else {
                fillPixelRect(in: ctx, center: pt, width: px * 1.5, height: px * 1.5, color: color, alpha: burstAlpha)
            }
        }
    }

    /// 11x11 gold-rimmed green completion medal for `worker_done`.
    private func drawMedalToken(center: CGPoint, alpha: CGFloat, in ctx: CGContext) {
        let size = 11
        let ox = snap(center.x - CGFloat(size) * px * 0.5)
        let oy = snap(center.y - CGFloat(size) * px * 0.5)
        let gold = RGB(0xF6C945)
        let goldDark = RGB(0xB87E0E)
        let fill = RGB(0x31B56B)
        let check = RGB(0xFFFDF2)

        func p(_ x: Int, _ y: Int, _ c: RGB) {
            ctx.setFillColor(c.cgColor(alpha: alpha))
            ctx.fill(CGRect(x: ox + CGFloat(x) * px, y: oy + CGFloat(y) * px, width: px, height: px))
        }

        for y in 0..<size {
            for x in 0..<size {
                let isCorner = (x == 0 || x == size - 1) && (y == 0 || y == size - 1)
                if isCorner { continue }
                let isOuter = (x == 0 || x == size - 1 || y == 0 || y == size - 1)
                let isInnerGold = (x == 1 || x == size - 2 || y == 1 || y == size - 2)
                p(x, y, isOuter ? goldDark : (isInnerGold ? gold : fill))
            }
        }
        let checkCoords: [(Int, Int)] = [(3, 5), (4, 4), (5, 3), (6, 4), (7, 5), (8, 6)]
        for (cx, cy) in checkCoords {
            p(cx, cy, check)
        }
    }

    private func drawCollabSparkles(
        from: CGPoint,
        control: CGPoint,
        to: CGPoint,
        progress: CGFloat,
        alpha: CGFloat,
        in ctx: CGContext
    ) {
        let starGold = darkMode ? RGB(0xF6D96B) : RGB(0xD99B16)
        let starCyan = darkMode ? RGB(0x7CE6EC) : RGB(0x289AB8)
        let pulse = sin(progress * .pi)
        guard pulse > 0.02 else { return }

        // Very subtle dotted suggestion near the middle only (never heavy lines)
        for t: CGFloat in [0.34, 0.42, 0.58, 0.66] {
            let pt = quadBezier(from: from, control: control, to: to, t: t)
            fillPixelRect(in: ctx, center: pt, width: px, height: px, color: starCyan, alpha: alpha * 0.26 * pulse)
        }

        let mid = quadBezier(from: from, control: control, to: to, t: 0.5)
        let drift = (progress - 0.5) * 10.0
        let leftStar = CGPoint(x: mid.x - 10.0 + drift * 0.4, y: mid.y + 4.0 * pulse)
        let rightStar = CGPoint(x: mid.x + 10.0 - drift * 0.4, y: mid.y - 3.0 * pulse)

        drawCrossStar(center: leftStar, armLength: pulse > 0.45 ? 2 : 1, color: starGold, alpha: alpha * (0.45 + 0.5 * pulse), in: ctx)
        drawCrossStar(center: rightStar, armLength: pulse > 0.55 ? 2 : 1, color: starCyan, alpha: alpha * (0.45 + 0.5 * pulse), in: ctx)
    }

    private func drawCrossStar(
        center: CGPoint,
        armLength: Int,
        color: RGB,
        alpha: CGFloat,
        in ctx: CGContext
    ) {
        let cx = snap(center.x)
        let cy = snap(center.y)
        ctx.setFillColor(RGB(0xFFFFFF).cgColor(alpha: alpha))
        ctx.fill(CGRect(x: cx, y: cy, width: px, height: px))
        ctx.setFillColor(color.cgColor(alpha: alpha))
        for i in 1...armLength {
            let offset = CGFloat(i) * px
            ctx.fill(CGRect(x: cx - offset, y: cy, width: px, height: px))
            ctx.fill(CGRect(x: cx + offset, y: cy, width: px, height: px))
            ctx.fill(CGRect(x: cx, y: cy - offset, width: px, height: px))
            ctx.fill(CGRect(x: cx, y: cy + offset, width: px, height: px))
        }
    }

    /// 11x8 logical pixel envelope/parcel with crisp dark outline and colored wax seal.
    private func drawEnvelopeToken(center: CGPoint, waxColor: RGB, alpha: CGFloat, in ctx: CGContext) {
        let w = 11
        let h = 8
        let ox = snap(center.x - CGFloat(w) * px * 0.5)
        let oy = snap(center.y - CGFloat(h) * px * 0.5)
        let ink = RGB(0x241E30)
        let paper = RGB(0xFFFBF0)
        let shade = RGB(0xC4B08B)

        func p(_ x: Int, _ y: Int, _ c: RGB) {
            ctx.setFillColor(c.cgColor(alpha: alpha))
            ctx.fill(CGRect(x: ox + CGFloat(x) * px, y: oy + CGFloat(y) * px, width: px, height: px))
        }

        // Shadow offset
        ctx.setFillColor(RGB(0x140E21).cgColor(alpha: alpha * 0.28))
        ctx.fill(CGRect(x: ox + px, y: oy - px, width: CGFloat(w) * px, height: CGFloat(h) * px))

        // Body & outline
        for y in 0..<h {
            for x in 0..<w {
                let isBorder = (x == 0 || x == w - 1 || y == 0 || y == h - 1)
                p(x, y, isBorder ? ink : (y == 1 ? shade : paper))
            }
        }

        // Envelope V-flap lines
        let flapCoords: [(Int, Int)] = [
            (1, 6), (2, 5), (3, 4), (4, 3),
            (9, 6), (8, 5), (7, 4), (6, 3),
            (5, 2)
        ]
        for (fx, fy) in flapCoords {
            p(fx, fy, shade)
        }

        // Center wax seal
        p(5, 3, waxColor)
        p(5, 4, waxColor)
        p(4, 3, waxColor)
        p(6, 3, waxColor)
    }

    /// 9x11 logical pixel rounded question badge (blue/gold accent).
    private func drawQuestionToken(center: CGPoint, alpha: CGFloat, in ctx: CGContext) {
        let w = 9
        let h = 11
        let ox = snap(center.x - CGFloat(w) * px * 0.5)
        let oy = snap(center.y - CGFloat(h) * px * 0.5)
        let ink = darkMode ? RGB(0x6ED4F5) : RGB(0x1B5E80)
        let bg = darkMode ? RGB(0x1E3342) : RGB(0xFFF6D6)
        let glyph = darkMode ? RGB(0xFFE07D) : RGB(0xB86406)

        func p(_ x: Int, _ y: Int, _ c: RGB) {
            ctx.setFillColor(c.cgColor(alpha: alpha))
            ctx.fill(CGRect(x: ox + CGFloat(x) * px, y: oy + CGFloat(y) * px, width: px, height: px))
        }

        for y in 0..<h {
            for x in 0..<w {
                let isCorner = (x == 0 || x == w - 1) && (y == 0 || y == h - 1)
                if isCorner { continue }
                let isBorder = (x == 0 || x == w - 1 || y == 0 || y == h - 1)
                p(x, y, isBorder ? ink : bg)
            }
        }

        // Crisp `?`
        let qCoords: [(Int, Int)] = [
            (3, 8), (4, 8), (5, 8),
            (2, 7), (6, 7),
            (5, 6),
            (4, 5),
            (4, 4),
            (4, 2)
        ]
        for (qx, qy) in qCoords {
            p(qx, qy, glyph)
        }
    }

    /// 10x10 logical pixel green confirmation badge with white checkmark.
    private func drawCheckToken(center: CGPoint, alpha: CGFloat, in ctx: CGContext) {
        let size = 10
        let ox = snap(center.x - CGFloat(size) * px * 0.5)
        let oy = snap(center.y - CGFloat(size) * px * 0.5)
        let border = RGB(0x1D663D)
        let fill = RGB(0x41BF75)
        let hi = RGB(0x7AEBA6)
        let check = RGB(0xFFFFFF)

        func p(_ x: Int, _ y: Int, _ c: RGB) {
            ctx.setFillColor(c.cgColor(alpha: alpha))
            ctx.fill(CGRect(x: ox + CGFloat(x) * px, y: oy + CGFloat(y) * px, width: px, height: px))
        }

        for y in 0..<size {
            for x in 0..<size {
                let isCorner = (x == 0 || x == size - 1) && (y == 0 || y == size - 1)
                if isCorner { continue }
                let isBorder = (x == 0 || x == size - 1 || y == 0 || y == size - 1)
                p(x, y, isBorder ? border : (y == size - 2 ? hi : fill))
            }
        }

        let checkCoords: [(Int, Int)] = [
            (2, 4), (3, 3), (4, 2),
            (5, 3), (6, 4), (7, 5), (7, 6)
        ]
        for (cx, cy) in checkCoords {
            p(cx, cy, check)
        }
    }

    private func fillPixelRect(
        in ctx: CGContext,
        center: CGPoint,
        width: CGFloat,
        height: CGFloat,
        color: RGB,
        alpha: CGFloat
    ) {
        ctx.setFillColor(color.cgColor(alpha: alpha))
        ctx.fill(CGRect(
            x: snap(center.x - width * 0.5),
            y: snap(center.y - height * 0.5),
            width: width,
            height: height
        ))
    }

    private func quadBezier(from: CGPoint, control: CGPoint, to: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1.0 - t
        return CGPoint(
            x: u * u * from.x + 2.0 * u * t * control.x + t * t * to.x,
            y: u * u * from.y + 2.0 * u * t * control.y + t * t * to.y
        )
    }

    private func easeInOutCubic(_ t: CGFloat) -> CGFloat {
        if t < 0.5 {
            return 4.0 * t * t * t
        }
        let inv = -2.0 * t + 2.0
        return 1.0 - (inv * inv * inv) / 2.0
    }

    private func fadeEnvelope(for progress: CGFloat) -> CGFloat {
        if progress < 0.12 {
            return progress / 0.12
        }
        if progress > 0.82 {
            return max(0.0, (1.0 - progress) / 0.18)
        }
        return 1.0
    }

    private func snap(_ value: CGFloat) -> CGFloat {
        (value / px).rounded() * px
    }
}

/// Non-activating, click-through transparent overlay window for cross-bot handoff/collab animations.
/// Stays ordered out whenever there are no active links for zero idle rendering overhead.
public final class InteractionOverlayPanel: NSPanel {
    public let overlayView: InteractionOverlayView

    public init(contentRect: NSRect = NSRect(x: 0, y: 0, width: 1, height: 1)) {
        self.overlayView = InteractionOverlayView(frame: NSRect(origin: .zero, size: contentRect.size))
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        isMovableByWindowBackground = false
        animationBehavior = .none
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle
        ]
        overlayView.autoresizingMask = [.width, .height]
        contentView = overlayView
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public func update(links: [InteractionVisualLink], screenFrame: CGRect, darkMode: Bool) {
        guard !links.isEmpty else {
            overlayView.update(links: [], origin: .zero, darkMode: darkMode)
            if isVisible {
                orderOut(nil)
            }
            return
        }

        if abs(frame.origin.x - screenFrame.origin.x) > 0.5 ||
            abs(frame.origin.y - screenFrame.origin.y) > 0.5 ||
            abs(frame.size.width - screenFrame.size.width) > 0.5 ||
            abs(frame.size.height - screenFrame.size.height) > 0.5 {
            setFrame(screenFrame, display: false)
            overlayView.frame = NSRect(origin: .zero, size: screenFrame.size)
        }

        overlayView.update(links: links, origin: screenFrame.origin, darkMode: darkMode)
        if !isVisible {
            orderFrontRegardless()
        }
    }
}
