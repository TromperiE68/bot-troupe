import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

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
    public let receiverBurstPhase: CGFloat
    public let reduceMotion: Bool
    public let particlesEnabled: Bool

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
        receiverBurstPhase: CGFloat = 0.0,
        reduceMotion: Bool = false,
        particlesEnabled: Bool = true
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
        self.receiverBurstPhase = min(max(receiverBurstPhase, 0.0), 1.0)
        self.reduceMotion = reduceMotion
        self.particlesEnabled = particlesEnabled
    }
}

/// Transparent click-through view rendering Stardew Valley style flying sealed letters/scrolls,
/// starlight flight trails, and two-stage 68% arrival starburst blooms.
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

        var heroAsset: StardewVFXAssetKey {
            switch self {
            case .handoff: return .collabLetter
            case .dispatch: return .collabScroll
            case .question: return .emoteAsking
            case .reply: return .collabReplySeal
            case .workerDone: return .collabMedal
            case .collab: return .fxStarMote
            }
        }

        var heroSizePt: CGFloat {
            switch self {
            case .handoff: return 38.0
            case .dispatch: return 40.0
            case .question: return 34.0
            case .reply: return 34.0
            case .workerDone: return 36.0
            case .collab: return 28.0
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

        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)

        for link in links {
            drawLink(link, in: ctx)
        }
    }

    private func drawLink(_ link: InteractionVisualLink, in ctx: CGContext) {
        let timing = StardewInteractionTiming.evaluate(overallProgress: Double(link.progress))
        let from = CGPoint(x: link.fromPoint.x - screenOrigin.x, y: link.fromPoint.y - screenOrigin.y)
        let to = CGPoint(x: link.toPoint.x - screenOrigin.x, y: link.toPoint.y - screenOrigin.y)
        let kind = VisualKind(raw: link.kindRaw)

        let dx = to.x - from.x
        let dy = to.y - from.y
        let dist = hypot(dx, dy)
        let arcHeight = min(max(dist * 0.24, 30.0), 108.0)
        let control = CGPoint(x: (from.x + to.x) * 0.5, y: max(from.y, to.y) + arcHeight)

        let envelopeAlpha: CGFloat = link.reduceMotion ? 0.94 : fadeEnvelope(for: link.progress)
        guard envelopeAlpha > 0.01 else { return }

        if kind == .collab {
            drawCollabSparkles(
                from: from,
                control: control,
                to: to,
                progress: link.reduceMotion ? 0.5 : link.progress,
                alpha: envelopeAlpha,
                particlesEnabled: link.particlesEnabled,
                in: ctx
            )
            return
        }

        let glowGold = darkMode ? RGB(0xFFE07D) : RGB(0xF5B935)
        let glowSky = darkMode ? RGB(0x78DDF7) : RGB(0x3BA6D9)
        let accentGlow: RGB = {
            switch kind {
            case .handoff, .workerDone: return glowGold
            case .dispatch, .question: return glowSky
            case .reply: return darkMode ? RGB(0x73E8A4) : RGB(0x2EA664)
            case .collab: return glowGold
            }
        }()

        // Warm starlight arc guide dots (subtle & crisp, static under reduceMotion).
        if link.particlesEnabled {
            let dotCount = max(7, min(26, Int((dist / 22.0).rounded())))
            let phaseShift: CGFloat = link.reduceMotion ? 0.0 : link.progress * 0.42
            for i in 0...dotCount where i % 2 == 0 {
                let baseT = CGFloat(i) / CGFloat(dotCount)
                let t = (baseT + phaseShift).truncatingRemainder(dividingBy: 1.0)
                let pt = quadBezier(from: from, control: control, to: to, t: t)
                let edgeFade = sin(t * .pi)
                let dotAlpha = envelopeAlpha * (0.22 + 0.44 * edgeFade) * CGFloat(max(0.35, timing.parcelAlpha))
                let color = (i % 4 == 0) ? glowGold : accentGlow
                let r: CGFloat = (i % 4 == 0) ? 2.4 : 1.7
                ctx.setFillColor(color.cgColor(alpha: dotAlpha))
                ctx.fillEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2.0, height: r * 2.0))
            }
        }

        let flightT: CGFloat = link.reduceMotion ? 0.5 : easeInOutCubic(CGFloat(timing.flightProgress))
        let currentPt = quadBezier(from: from, control: control, to: to, t: flightT)
        let tangent = quadBezierTangent(from: from, control: control, to: to, t: flightT)
        let rawBank = atan2(tangent.y, tangent.x)
        let bankAngle: CGFloat = {
            if link.reduceMotion { return 0.0 }
            switch kind {
            case .handoff, .dispatch:
                return max(-0.34, min(0.34, rawBank * 0.28))
            default:
                return sin(flightT * .pi * 2.0) * 0.08
            }
        }()

        // Sender launch flourish + Starlight flight trail + 68% Receiver arrival starburst
        if !link.reduceMotion && link.particlesEnabled {
            let parcelAlpha = CGFloat(timing.parcelAlpha)
            if parcelAlpha > 0.05 {
                let trailSteps = (kind == .handoff || kind == .dispatch) ? 4 : 3
                for step in 1...trailSteps {
                    let trailT = max(0.0, flightT - CGFloat(step) * 0.068)
                    guard trailT > 0.01 else { continue }
                    let trailPt = quadBezier(from: from, control: control, to: to, t: trailT)
                    let trailAlpha = envelopeAlpha * parcelAlpha * max(0.18, 0.85 - CGFloat(step) * 0.17)
                    let trailSize = max(12.0, 24.0 - CGFloat(step) * 3.0)
                    let rot = CGFloat(step) * 0.45 + flightT * 2.4
                    drawVFXSprite(
                        .fxStarMote,
                        center: trailPt,
                        size: trailSize,
                        alpha: trailAlpha,
                        rotationRad: rot,
                        in: ctx
                    )
                }
            }

            let effectiveSenderBurst = max(link.senderBurst, CGFloat(timing.senderBurst))
            if effectiveSenderBurst > 0.02 {
                let launchScale = 0.72 + (1.0 - effectiveSenderBurst) * 0.45
                drawSoftHalo(center: from, radius: 22.0 * launchScale, color: glowGold, alpha: envelopeAlpha * effectiveSenderBurst * 0.34, in: ctx)
                drawVFXSprite(
                    .fxImpactBurst1,
                    center: from,
                    size: 34.0 * launchScale,
                    alpha: envelopeAlpha * effectiveSenderBurst * 0.86,
                    rotationRad: (1.0 - effectiveSenderBurst) * 0.45,
                    in: ctx
                )
            }

            let effectiveReceiverBurst = max(link.receiverBurst, CGFloat(timing.receiverBurst))
            let effectiveBurstPhase = link.receiverBurstPhase > 0.001 ? link.receiverBurstPhase : CGFloat(timing.receiverBurstPhase)
            if effectiveReceiverBurst > 0.02 {
                drawArrivalStarburst(
                    center: to,
                    strength: effectiveReceiverBurst,
                    phase: effectiveBurstPhase,
                    haloColor: accentGlow,
                    alpha: envelopeAlpha,
                    in: ctx
                )
            }
        }

        // Flying Stardew Valley hero parcel/emblem
        let parcelAlpha = link.reduceMotion ? envelopeAlpha : (envelopeAlpha * CGFloat(timing.parcelAlpha))
        if parcelAlpha > 0.02 {
            let popScale: CGFloat = link.reduceMotion
                ? 1.0
                : (0.86 + 0.18 * sin(min(flightT, 1.0) * .pi))
            let heroSize = kind.heroSizePt * popScale

            // Warm subtle aura behind the flying letter/scroll so it pops on any wallpaper
            drawSoftHalo(
                center: currentPt,
                radius: heroSize * 0.56,
                color: accentGlow,
                alpha: parcelAlpha * (darkMode ? 0.32 : 0.24),
                in: ctx
            )

            drawVFXSprite(
                kind.heroAsset,
                center: currentPt,
                size: heroSize,
                alpha: parcelAlpha,
                rotationRad: bankAngle,
                in: ctx
            )

            if kind == .workerDone && !link.reduceMotion && link.particlesEnabled {
                let orbit = flightT * .pi * 2.0
                let sparkA = CGPoint(x: currentPt.x + cos(orbit) * 18.0, y: currentPt.y + sin(orbit) * 14.0)
                drawVFXSprite(.fxStarMote, center: sparkA, size: 17.0, alpha: parcelAlpha * 0.9, rotationRad: orbit * 0.5, in: ctx)
            }
        }
    }

    /// Two-stage Stardew Valley arrival magic starburst blooming on receiver at 68% arrival.
    private func drawArrivalStarburst(
        center: CGPoint,
        strength: CGFloat,
        phase: CGFloat,
        haloColor: RGB,
        alpha: CGFloat,
        in ctx: CGContext
    ) {
        let burstAlpha = alpha * strength
        let expansion = 0.72 + phase * 0.62
        let ringSize = 46.0 * expansion

        drawSoftHalo(center: center, radius: ringSize * 0.52, color: haloColor, alpha: burstAlpha * 0.36, in: ctx)

        // Stage 1 -> Stage 2 crossfade between inner compact ring and wide radiant starburst ring
        let primaryKey: StardewVFXAssetKey = phase < 0.48 ? .fxImpactBurst1 : .fxImpactBurst2
        drawVFXSprite(
            primaryKey,
            center: center,
            size: ringSize,
            alpha: burstAlpha * 0.96,
            rotationRad: phase * 0.55,
            in: ctx
        )

        // Two orbiting golden/sky-blue starlight motes radiating outward
        let spread = 16.0 + phase * 18.0
        for idx in 0..<2 {
            let angle = (idx == 0 ? 0.32 : 1.32) * .pi + phase * 0.85
            let pt = CGPoint(x: center.x + cos(angle) * spread, y: center.y + sin(angle) * spread)
            drawVFXSprite(
                .fxStarMote,
                center: pt,
                size: 18.0 * (1.0 - phase * 0.25),
                alpha: burstAlpha * 0.92,
                rotationRad: -phase * 1.1,
                in: ctx
            )
        }
    }

    private func drawCollabSparkles(
        from: CGPoint,
        control: CGPoint,
        to: CGPoint,
        progress: CGFloat,
        alpha: CGFloat,
        particlesEnabled: Bool,
        in ctx: CGContext
    ) {
        let pulse = sin(progress * .pi)
        guard pulse > 0.02 else { return }

        let mid = quadBezier(from: from, control: control, to: to, t: 0.5)
        let drift = (progress - 0.5) * 14.0
        let leftStar = CGPoint(x: mid.x - 14.0 + drift * 0.4, y: mid.y + 5.0 * pulse)
        let rightStar = CGPoint(x: mid.x + 14.0 - drift * 0.4, y: mid.y - 4.0 * pulse)

        if particlesEnabled {
            drawSoftHalo(center: mid, radius: 26.0, color: darkMode ? RGB(0xFFE07D) : RGB(0xF5B935), alpha: alpha * pulse * 0.24, in: ctx)
            drawVFXSprite(.highlightDone, center: leftStar, size: 24.0 * (0.85 + 0.25 * pulse), alpha: alpha * (0.45 + 0.55 * pulse), rotationRad: drift * 0.02, in: ctx)
            drawVFXSprite(.fxStarMote, center: rightStar, size: 22.0 * (0.85 + 0.25 * pulse), alpha: alpha * (0.45 + 0.55 * pulse), rotationRad: -drift * 0.02, in: ctx)
        } else {
            drawVFXSprite(.fxStarMote, center: mid, size: 22.0, alpha: alpha * pulse * 0.85, rotationRad: 0.0, in: ctx)
        }
    }

    private func drawSoftHalo(
        center: CGPoint,
        radius: CGFloat,
        color: RGB,
        alpha: CGFloat,
        in ctx: CGContext
    ) {
        guard alpha > 0.01, radius > 1.0 else { return }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let colors = [color.cgColor(alpha: alpha), color.cgColor(alpha: 0.0)] as CFArray
        let locations: [CGFloat] = [0.0, 1.0]
        guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations) else {
            return
        }
        ctx.saveGState()
        ctx.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 0.0,
            endCenter: center,
            endRadius: radius,
            options: []
        )
        ctx.restoreGState()
    }

    private func drawVFXSprite(
        _ key: StardewVFXAssetKey,
        center: CGPoint,
        size: CGFloat,
        alpha: CGFloat,
        rotationRad: CGFloat,
        in ctx: CGContext
    ) {
        guard alpha > 0.01, size > 1.0, let img = StardewVFXAssetStore.shared.image(for: key) else {
            return
        }
        ctx.saveGState()
        ctx.setAlpha(alpha)
        ctx.translateBy(x: center.x, y: center.y)
        if abs(rotationRad) > 0.002 {
            ctx.rotate(by: rotationRad)
        }
        let rect = CGRect(x: -size * 0.5, y: -size * 0.5, width: size, height: size)
        ctx.draw(img, in: rect)
        ctx.restoreGState()
    }

    private func quadBezier(from: CGPoint, control: CGPoint, to: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1.0 - t
        return CGPoint(
            x: u * u * from.x + 2.0 * u * t * control.x + t * t * to.x,
            y: u * u * from.y + 2.0 * u * t * control.y + t * t * to.y
        )
    }

    private func quadBezierTangent(from: CGPoint, control: CGPoint, to: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1.0 - t
        return CGPoint(
            x: 2.0 * u * (control.x - from.x) + 2.0 * t * (to.x - control.x),
            y: 2.0 * u * (control.y - from.y) + 2.0 * t * (to.y - control.y)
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
        if progress < 0.08 {
            return progress / 0.08
        }
        if progress > 0.90 {
            return max(0.0, (1.0 - progress) / 0.10)
        }
        return 1.0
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

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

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
            overlayView.frame = NSRect(origin: .zero, size: self.frame.size)
        }

        overlayView.update(links: links, origin: self.frame.origin, darkMode: darkMode)
        if !isVisible {
            overlayView.displayIfNeeded()
            orderFrontRegardless()
        }
    }
}
