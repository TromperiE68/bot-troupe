import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

/// Lightweight transparent non-activating floating panel for a single desktop pet.
/// Never steals keyboard focus or activates the app, while allowing native clicks, drags, and right-click menus.
final class PetPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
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
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Independent click-through floating panel for a single pet's retro pixel speech cloud.
/// Always stays strictly one window level above `PetPanel` so sprites never obscure bubbles.
final class BubblePanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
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
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class BubbleView: NSView {
    private let renderer = PixelBubbleRenderer()
    private var layout: PixelBubbleRenderer.SingleBubbleLayout?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { false }

    func update(layout: PixelBubbleRenderer.SingleBubbleLayout?) {
        self.layout = layout
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        guard let layout else { return }
        renderer.draw(layout, in: ctx)
    }
}

protocol PetSpriteViewDelegate: AnyObject {
    func petView(_ view: PetSpriteView, didChangeHover hovering: Bool)
    func petView(_ view: PetSpriteView, didBeginDragAtScreenCenter center: CGPoint)
    func petView(_ view: PetSpriteView, didDragToScreenCenter center: CGPoint)
    func petView(_ view: PetSpriteView, didDropAtScreenCenter center: CGPoint)
    func petViewDidCancelDrag(_ view: PetSpriteView)
    func petViewDidClick(_ view: PetSpriteView)
    func petViewDidDoubleClick(_ view: PetSpriteView)
    func petViewMenuItems(_ view: PetSpriteView) -> [PetContextMenuItem]
    func petView(_ view: PetSpriteView, didSelectMenuAction action: PetContextMenuAction)
    func petView(_ view: PetSpriteView, didChangeMenuOpen open: Bool)
    func petViewContextMenu(_ view: PetSpriteView) -> NSMenu?
}

extension PetSpriteViewDelegate {
    func petViewContextMenu(_ view: PetSpriteView) -> NSMenu? { nil }
}

final class PetSpriteView: NSView {
    let botId: String
    weak var delegate: PetSpriteViewDelegate?

    private var currentImage: CGImage?
    private var currentBadgeImage: CGImage?
    private var currentSessionCountBadgeImage: CGImage?
    private var facingMirrored: Bool = false
    private var spriteSize: CGSize = CGSize(width: 96, height: 104)
    private var isDraggingVisual: Bool = false
    private var dragSwayAngle: CGFloat = 0.0
    private var hopOffsetY: CGFloat = 0.0
    private var squashScaleX: CGFloat = 1.0
    private var squashScaleY: CGFloat = 1.0
    private var secondaryTiltRad: CGFloat = 0.0
    private var secondarySparkKind: String? = nil
    private var secondarySparkStep: Int = 0
    private var isHovering: Bool = false
    private var dragTracker = DragInteractionTracker(thresholdPt: 5.0)
    private var trackingArea: NSTrackingArea?
    private var menuActionsByTag: [Int: PetContextMenuAction] = [:]
    private var escKeyMonitor: Any?
    private var pendingClickWorkItem: DispatchWorkItem?
    private static let doubleClickCancelDelaySec: TimeInterval = 0.20

    static func paddingX(for spriteSize: CGSize) -> CGFloat {
        max(12.0, (spriteSize.width * 0.14).rounded())
    }

    static func paddingTop(for spriteSize: CGSize) -> CGFloat {
        max(18.0, (spriteSize.height * 0.20).rounded())
    }

    static func paddingBottom(for spriteSize: CGSize) -> CGFloat {
        max(8.0, (spriteSize.height * 0.08).rounded())
    }

    init(botId: String, frame: NSRect) {
        self.botId = botId
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(botId)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        cancelPendingClick()
        removeEscMonitor()
    }

    private func cancelPendingClick() {
        pendingClickWorkItem?.cancel()
        pendingClickWorkItem = nil
    }

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        let padX = Self.paddingX(for: spriteSize)
        let padBottom = Self.paddingBottom(for: spriteSize)
        let hitRect = CGRect(
            x: padX + spriteSize.width * 0.20,
            y: padBottom,
            width: spriteSize.width * 0.60,
            height: spriteSize.height * 0.84
        )
        addCursorRect(hitRect, cursor: isDraggingVisual ? .closedHand : .openHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func torsoHitRectInView() -> CGRect {
        let padX = Self.paddingX(for: spriteSize)
        let padBottom = Self.paddingBottom(for: spriteSize)
        return CGRect(
            x: padX + spriteSize.width * 0.20,
            y: padBottom,
            width: spriteSize.width * 0.60,
            height: spriteSize.height * 0.84
        )
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point) else { return nil }
        // Tight visible torso hit-box (60% width x 84% height) so transparent margins never swallow host clicks
        return torsoHitRectInView().contains(point) ? self : nil
    }

    func update(
        image: CGImage?,
        displayName: String,
        spriteSize: CGSize,
        isDragging: Bool,
        dragSwayAngle: CGFloat,
        hopOffsetY: CGFloat,
        squashScaleX: CGFloat,
        squashScaleY: CGFloat,
        badgeImage: CGImage? = nil,
        facingMirrored: Bool = false,
        sessionCountBadgeImage: CGImage? = nil,
        secondaryTiltRad: CGFloat = 0.0,
        secondarySparkKind: String? = nil,
        secondarySparkStep: Int = 0
    ) {
        let sizeOrDragChanged = (self.spriteSize != spriteSize) || (self.isDraggingVisual != isDragging)
        self.currentImage = image
        self.currentBadgeImage = badgeImage
        self.currentSessionCountBadgeImage = sessionCountBadgeImage
        self.facingMirrored = facingMirrored
        self.spriteSize = spriteSize
        self.isDraggingVisual = isDragging
        self.dragSwayAngle = dragSwayAngle
        self.hopOffsetY = hopOffsetY
        self.squashScaleX = squashScaleX
        self.squashScaleY = squashScaleY
        self.secondaryTiltRad = secondaryTiltRad
        self.secondarySparkKind = secondarySparkKind
        self.secondarySparkStep = secondarySparkStep
        if accessibilityLabel() != displayName {
            setAccessibilityLabel(displayName)
        }
        if sizeOrDragChanged {
            window?.invalidateCursorRects(for: self)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        guard let image = currentImage else { return }

        ctx.saveGState()
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)

        let padX = Self.paddingX(for: spriteSize)
        let padBottom = Self.paddingBottom(for: spriteSize)
        let baseRect = CGRect(
            x: padX,
            y: padBottom + hopOffsetY,
            width: spriteSize.width,
            height: spriteSize.height
        )

        func drawSpriteImage(in rect: CGRect) {
            if facingMirrored {
                ctx.saveGState()
                ctx.translateBy(x: rect.midX, y: 0.0)
                ctx.scaleBy(x: -1.0, y: 1.0)
                ctx.translateBy(x: -rect.midX, y: 0.0)
                ctx.draw(image, in: rect)
                ctx.restoreGState()
            } else {
                ctx.draw(image, in: rect)
            }
        }

        if isDraggingVisual {
            let shadowRect = CGRect(
                x: baseRect.midX - spriteSize.width * 0.24,
                y: padBottom,
                width: spriteSize.width * 0.48,
                height: 6.0
            )
            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.10, blue: 0.18, alpha: 0.24))
            ctx.fillEllipse(in: shadowRect)

            let liftedRect = baseRect.offsetBy(dx: 0.0, dy: 5.0)
            let pivot = CGPoint(x: liftedRect.midX, y: liftedRect.maxY - spriteSize.height * 0.25)
            ctx.translateBy(x: pivot.x, y: pivot.y)
            ctx.rotate(by: dragSwayAngle)
            ctx.scaleBy(x: 1.04, y: 1.04)
            ctx.translateBy(x: -pivot.x, y: -pivot.y)
            drawSpriteImage(in: liftedRect)
        } else if abs(squashScaleX - 1.0) > 0.002 || abs(squashScaleY - 1.0) > 0.002 || abs(secondaryTiltRad) > 0.002 {
            // Foot-anchored secondary motion (breath squash/stretch + subtle tilt + landing squash)
            let pivot = CGPoint(x: baseRect.midX, y: baseRect.minY)
            ctx.translateBy(x: pivot.x, y: pivot.y)
            if abs(secondaryTiltRad) > 0.002 {
                ctx.rotate(by: secondaryTiltRad)
            }
            ctx.scaleBy(x: squashScaleX, y: squashScaleY)
            ctx.translateBy(x: -pivot.x, y: -pivot.y)
            drawSpriteImage(in: baseRect)
        } else {
            drawSpriteImage(in: baseRect)
        }

        ctx.restoreGState()

        // Lightweight low-frequency 16-bit secondary pixel particles (zzz / doze / proud / thinking).
        if !isDraggingVisual, let spark = secondarySparkKind {
            drawSecondaryParticles(kind: spark, step: secondarySparkStep, baseRect: baseRect, in: ctx)
        }

        // Render activity badge upright in the top-right corner (never mirrored or clipped).
        if let badge = currentBadgeImage {
            ctx.saveGState()
            ctx.interpolationQuality = .none
            ctx.setShouldAntialias(false)
            let badgeSize = min(max(22.0, (spriteSize.width * 0.29).rounded()), 36.0)
            let badgeX = min(bounds.maxX - badgeSize - 1.0, baseRect.maxX - badgeSize * 0.55).rounded()
            let badgeY = min(bounds.maxY - badgeSize - 1.0, baseRect.maxY - badgeSize * 0.52).rounded()
            ctx.draw(badge, in: CGRect(x: badgeX, y: badgeY, width: badgeSize, height: badgeSize))
            ctx.restoreGState()
        }

        // Render concurrent-session `×N` badge upright in the top-left corner (never mirrored, overlapping, or clipped).
        if let countBadge = currentSessionCountBadgeImage, countBadge.height > 0 {
            ctx.saveGState()
            ctx.interpolationQuality = .none
            ctx.setShouldAntialias(false)
            let targetH = min(max(18.0, (spriteSize.height * 0.20).rounded()), 26.0)
            let aspect = CGFloat(countBadge.width) / CGFloat(countBadge.height)
            let badgeW = min(max(targetH, (targetH * aspect).rounded()), max(24.0, bounds.width * 0.55))
            let badgeX = max(1.0, min(bounds.maxX - badgeW - 1.0, baseRect.minX - badgeW * 0.18)).rounded()
            let badgeY = max(1.0, min(bounds.maxY - targetH - 1.0, baseRect.maxY - targetH * 0.55)).rounded()
            ctx.draw(countBadge, in: CGRect(x: badgeX, y: badgeY, width: badgeW, height: targetH))
            ctx.restoreGState()
        }
    }

    private func drawSecondaryParticles(kind: String, step: Int, baseRect: CGRect, in ctx: CGContext) {
        ctx.saveGState()
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)
        let p: CGFloat = 2.0
        func fillPx(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) {
            ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: a))
            ctx.fill(CGRect(x: x.rounded(), y: y.rounded(), width: p, height: p))
        }
        let drift = CGFloat(step % 3) * 3.0
        switch kind {
        case "zzz":
            let ox = min(bounds.maxX - 18.0, baseRect.midX + 6.0)
            let oy = min(bounds.maxY - 18.0, baseRect.maxY - 8.0 + drift)
            let alpha: CGFloat = (step % 4 == 3) ? 0.45 : 0.90
            // Crisp miniature pixel `Z`
            for dx in [0, 1, 2] { fillPx(ox + CGFloat(dx) * p, oy + 2 * p, 0.72, 0.80, 0.98, alpha) }
            fillPx(ox + 1 * p, oy + 1 * p, 0.72, 0.80, 0.98, alpha)
            for dx in [0, 1, 2] { fillPx(ox + CGFloat(dx) * p, oy, 0.72, 0.80, 0.98, alpha) }
            let ox2 = ox + 9.0
            let oy2 = min(bounds.maxY - 10.0, oy + 7.0)
            fillPx(ox2, oy2 + p, 0.85, 0.90, 1.0, alpha * 0.75)
            fillPx(ox2 + p, oy2 + p, 0.85, 0.90, 1.0, alpha * 0.75)
            fillPx(ox2, oy2, 0.85, 0.90, 1.0, alpha * 0.75)
            fillPx(ox2 + p, oy2, 0.85, 0.90, 1.0, alpha * 0.75)
        case "doze":
            let ox = min(bounds.maxX - 14.0, baseRect.midX + 8.0)
            let oy = min(bounds.maxY - 14.0, baseRect.maxY - 10.0 + drift)
            fillPx(ox, oy + p, 0.78, 0.84, 0.98, 0.72)
            fillPx(ox + p, oy, 0.78, 0.84, 0.98, 0.72)
        case "proud":
            let lx = max(2.0, baseRect.minX + 6.0)
            let ly = min(bounds.maxY - 10.0, baseRect.maxY - 12.0 + (step % 2 == 0 ? 0.0 : 3.0))
            fillPx(lx, ly, 1.0, 0.85, 0.30, 0.95)
            fillPx(lx - p, ly, 1.0, 0.95, 0.65, 0.70)
            fillPx(lx + p, ly, 1.0, 0.95, 0.65, 0.70)
            fillPx(lx, ly - p, 1.0, 0.95, 0.65, 0.70)
            fillPx(lx, ly + p, 1.0, 0.95, 0.65, 0.70)
        case "thought":
            let ox = max(6.0, baseRect.minX + 10.0)
            let oy = min(bounds.maxY - 12.0, baseRect.maxY - 16.0)
            for i in 0..<3 {
                let active = (step % 3) == i
                fillPx(ox + CGFloat(i) * 5.0, oy + (active ? 2.0 : 0.0), active ? 0.36 : 0.70, active ? 0.88 : 0.74, active ? 0.90 : 0.84, active ? 0.92 : 0.45)
            }
        case "collab_send", "collab_recv":
            let ox = kind == "collab_send" ? min(bounds.maxX - 8.0, baseRect.maxX - 6.0) : max(4.0, baseRect.minX + 4.0)
            let oy = min(bounds.maxY - 12.0, baseRect.midY + 12.0 + drift * 0.5)
            fillPx(ox, oy, 0.96, 0.78, 0.28, 0.90)
            fillPx(ox + (kind == "collab_send" ? p : -p), oy + p, 0.48, 0.88, 0.66, 0.78)
        default:
            break
        }
        ctx.restoreGState()
    }

    // MARK: - Mouse, Trackpad Ctrl+Click, Esc Cancel & Context Menu Events

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        NSCursor.openHand.set()
        delegate?.petView(self, didChangeHover: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        if !isDraggingVisual {
            NSCursor.arrow.set()
        }
        delegate?.petView(self, didChangeHover: false)
    }

    override func mouseDown(with event: NSEvent) {
        // Support MacBook trackpad Ctrl+Click as right-click context menu
        if event.modifierFlags.contains(.control) {
            cancelPendingClick()
            showContextMenu(with: event)
            return
        }
        // Double-click cancels any pending single-click action and focuses the host app window.
        if event.clickCount >= 2 {
            cancelPendingClick()
            removeEscMonitor()
            _ = dragTracker.cancel()
            delegate?.petViewDidDoubleClick(self)
            return
        }
        guard let win = window else { return }
        let petOrigin = petScreenCenterBottom(for: win.frame)
        dragTracker.begin(mouseLocation: NSEvent.mouseLocation, petOrigin: petOrigin)
    }

    override func mouseDragged(with event: NSEvent) {
        let wasDragging = dragTracker.hasExceededThreshold
        let update = dragTracker.move(mouseLocation: NSEvent.mouseLocation)
        guard update.isDragging else { return }
        cancelPendingClick()
        if !wasDragging {
            NSCursor.closedHand.set()
            installEscMonitor()
            delegate?.petView(self, didBeginDragAtScreenCenter: update.origin)
        } else {
            delegate?.petView(self, didDragToScreenCenter: update.origin)
        }
    }

    override func mouseUp(with event: NSEvent) {
        removeEscMonitor()
        let outcome = dragTracker.end(mouseLocation: NSEvent.mouseLocation)
        if isHovering {
            NSCursor.openHand.set()
        } else {
            NSCursor.arrow.set()
        }
        switch outcome {
        case .click:
            // Delay single-click briefly so a follow-up double-click cancels pet click/TTS cleanly.
            cancelPendingClick()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingClickWorkItem = nil
                self.delegate?.petViewDidClick(self)
            }
            pendingClickWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.doubleClickCancelDelaySec, execute: work)
        case .dropped(let origin):
            cancelPendingClick()
            delegate?.petView(self, didDropAtScreenCenter: origin)
        case .none:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        showContextMenu(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        buildContextMenu()
    }

    private func installEscMonitor() {
        removeEscMonitor()
        escKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] evt in
            guard let self, evt.keyCode == 53 else { return } // 53 == Escape
            DispatchQueue.main.async {
                self.cancelActiveDrag()
            }
        }
    }

    private func removeEscMonitor() {
        if let monitor = escKeyMonitor {
            NSEvent.removeMonitor(monitor)
            escKeyMonitor = nil
        }
    }

    private func cancelActiveDrag() {
        removeEscMonitor()
        let wasDragging = dragTracker.cancel()
        if wasDragging {
            NSCursor.arrow.set()
            delegate?.petViewDidCancelDrag(self)
        }
    }

    private func buildContextMenu() -> NSMenu? {
        if let unified = delegate?.petViewContextMenu(self) {
            menuActionsByTag.removeAll()
            return unified
        }
        guard let delegate else { return nil }
        let modelItems = delegate.petViewMenuItems(self)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menuActionsByTag.removeAll()

        var nextTag = 1
        for item in modelItems {
            switch item {
            case .separator:
                menu.addItem(.separator())
            case .action(let title, let action):
                let mi = NSMenuItem(title: title, action: #selector(handleMenuItem(_:)), keyEquivalent: "")
                mi.target = self
                mi.tag = nextTag
                mi.isEnabled = true
                menuActionsByTag[nextTag] = action
                nextTag += 1
                menu.addItem(mi)
            }
        }
        return menu
    }

    private func showContextMenu(with event: NSEvent) {
        cancelPendingClick()
        removeEscMonitor()
        _ = dragTracker.cancel()
        guard let delegate, let menu = buildContextMenu() else { return }
        delegate.petView(self, didChangeMenuOpen: true)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        delegate.petView(self, didChangeMenuOpen: false)
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        guard let action = menuActionsByTag[sender.tag] else { return }
        delegate?.petView(self, didSelectMenuAction: action)
    }

    private func petScreenCenterBottom(for windowFrame: NSRect) -> CGPoint {
        let padX = Self.paddingX(for: spriteSize)
        let padBottom = Self.paddingBottom(for: spriteSize)
        return CGPoint(
            x: windowFrame.minX + padX + spriteSize.width * 0.5,
            y: windowFrame.minY + padBottom
        )
    }
}

struct PlannedBubblePlacement {
    let botId: String
    var frame: CGRect
    let screenCenterX: CGFloat
    let tailDirection: BubbleTailDirection
    let targetScreen: CGRect
    let popInProgress: CGFloat
}

/// Manages one pet's paired `PetPanel` + click-through `BubblePanel` and dirty-tracked rendering.
final class PetWindowPair {
    let botId: String
    let petPanel: PetPanel
    let spriteView: PetSpriteView
    let bubblePanel: BubblePanel
    let bubbleView: BubbleView

    private let bubbleRenderer = PixelBubbleRenderer()
    private(set) var isPetVisible: Bool = false
    private(set) var isBubbleVisible: Bool = false
    private(set) var isFullscreenSuppressed: Bool = false
    private(set) var isOptionPassthrough: Bool = false
    var isPreviewClickThrough: Bool = false {
        didSet {
            guard isPreviewClickThrough != oldValue else { return }
            recomputeEffectiveAlpha()
        }
    }
    private var alphaAnimGeneration: UInt64 = 0
    var peekUnionScreenRect: CGRect? = nil
    private var lastPetFrame: CGRect = .zero
    private var lastBubbleFrame: CGRect = .zero
    private var lastSpriteSize: CGSize = CGSize(width: 96, height: 104)
    private var lastRenderSignature: String = ""
    private var lastBubbleSignature: String = ""
    private var lastDragScreenX: Double?
    private var smoothedDragVelocityX: Double = 0.0
    private var lastVelocityTimestamp: Double = 0.0
    private var smoothedBobY: CGFloat = 0.0
    private var smoothedBreathX: CGFloat = 1.0
    private var smoothedBreathY: CGFloat = 1.0
    private var smoothedTiltRad: CGFloat = 0.0
    private var lastPoseKey: String = ""
    private var lastMotionUpdateAt: Double = 0.0
    private var staticJumpingCache: [String: Bool] = [:]

    init(botId: String, initialSize: CGSize, delegate: PetSpriteViewDelegate) {
        self.botId = botId
        let padX = PetSpriteView.paddingX(for: initialSize)
        let padBottom = PetSpriteView.paddingBottom(for: initialSize)
        let padTop = PetSpriteView.paddingTop(for: initialSize)
        let panelW = initialSize.width + padX * 2.0
        let panelH = initialSize.height + padBottom + padTop
        let rect = NSRect(x: 100, y: 100, width: panelW, height: panelH)
        self.petPanel = PetPanel(contentRect: rect)
        self.spriteView = PetSpriteView(botId: botId, frame: NSRect(origin: .zero, size: rect.size))
        self.spriteView.autoresizingMask = [.width, .height]
        self.spriteView.delegate = delegate
        self.petPanel.contentView = spriteView

        let bubbleRect = NSRect(x: 100, y: 220, width: 160, height: 64)
        self.bubblePanel = BubblePanel(contentRect: bubbleRect)
        self.bubbleView = BubbleView(frame: NSRect(origin: .zero, size: bubbleRect.size))
        self.bubbleView.autoresizingMask = [.width, .height]
        self.bubblePanel.contentView = bubbleView
    }

    /// Single source of truth for panel opacity and mouse hit-testing across fade, fullscreen, and Option passthrough states.
    func recomputeEffectiveAlpha() {
        if isFullscreenSuppressed {
            petPanel.alphaValue = 0.0
            petPanel.ignoresMouseEvents = true
            bubblePanel.alphaValue = 0.0
            return
        }
        petPanel.alphaValue = isOptionPassthrough ? 0.32 : 1.0
        petPanel.ignoresMouseEvents = isPreviewClickThrough || isOptionPassthrough
        bubblePanel.alphaValue = 1.0
    }

    private func targetPetAlpha() -> CGFloat {
        if isFullscreenSuppressed { return 0.0 }
        return isOptionPassthrough ? 0.32 : 1.0
    }

    func setSuppressedForFullscreen(_ suppressed: Bool) {
        guard isFullscreenSuppressed != suppressed else { return }
        isFullscreenSuppressed = suppressed
        alphaAnimGeneration &+= 1
        recomputeEffectiveAlpha()
    }

    func setOptionPassthrough(_ active: Bool) {
        guard isOptionPassthrough != active else { return }
        isOptionPassthrough = active
        alphaAnimGeneration &+= 1
        recomputeEffectiveAlpha()
    }

    func containsScreenPoint(_ point: CGPoint) -> Bool {
        guard isPetVisible, !isFullscreenSuppressed else { return false }
        let localX = point.x - lastPetFrame.minX
        let localY = point.y - lastPetFrame.minY
        return spriteView.torsoHitRectInView().contains(CGPoint(x: localX, y: localY))
    }

    func containsPeekHoverPoint(_ point: CGPoint) -> Bool {
        guard isPetVisible, !isFullscreenSuppressed else { return false }
        if let union = peekUnionScreenRect {
            return union.contains(point)
        }
        return containsScreenPoint(point)
    }

    func spriteScreenFrame() -> CGRect {
        let padX = PetSpriteView.paddingX(for: lastSpriteSize)
        let padBottom = PetSpriteView.paddingBottom(for: lastSpriteSize)
        return CGRect(
            x: lastPetFrame.minX + padX,
            y: lastPetFrame.minY + padBottom,
            width: lastSpriteSize.width,
            height: lastSpriteSize.height
        )
    }

    func spriteCenterScreenPoint() -> CGPoint {
        let r = spriteScreenFrame()
        return CGPoint(x: r.midX, y: r.minY + r.height * 0.56)
    }

    /// Snapshot helper for StageController / integration slice: renders `×N` strictly when `badgeCount >= 2`.
    static func sessionBadgeForSnapshot(_ snapshot: HarnessSnapshot, darkMode: Bool) -> (image: CGImage?, key: String) {
        guard let spec = SessionBadgeSpec.from(snapshot: snapshot),
              let image = ActivityBadgeRenderer.renderSessionCountBadge(count: spec.count, hasAsking: spec.isAmber, darkMode: darkMode) else {
            return (nil, "")
        }
        return (image, "\(spec.label)|\(spec.isAmber)|\(darkMode)")
    }

    static func sessionBadgeForSnapshot(_ snapshot: NamedBotSnapshot, darkMode: Bool) -> (image: CGImage?, key: String) {
        guard let spec = SessionBadgeSpec.from(snapshot: snapshot),
              let image = ActivityBadgeRenderer.renderSessionCountBadge(count: spec.count, hasAsking: spec.isAmber, darkMode: darkMode) else {
            return (nil, "")
        }
        return (image, "\(spec.label)|\(spec.isAmber)|\(darkMode)")
    }

    /// Snapshot helper: returns the winning session's strictly sanitized directory basename (or `nil`).
    static func bubbleBasenameForSnapshot(_ snapshot: HarnessSnapshot) -> String? {
        BubbleTextSanitizer.pickWinningBasename(from: snapshot)
    }

    static func bubbleBasenameForSnapshot(_ snapshot: NamedBotSnapshot) -> String? {
        BubbleTextSanitizer.pickWinningBasename(from: snapshot)
    }

    private func isStaticJumpingPack(_ pack: LoadedPetPack) -> Bool {
        if let cached = staticJumpingCache[pack.id] {
            return cached
        }
        guard let frames = pack.framesByAnimation[.jumping], frames.count >= 2 else {
            staticJumpingCache[pack.id] = true
            return true
        }
        func fingerprint(_ img: CGImage) -> Data? {
            let w = 8, h = 8
            let cs = CGColorSpaceCreateDeviceRGB()
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return nil
            }
            ctx.interpolationQuality = .none
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return Data(buf)
        }
        let first = fingerprint(frames[0])
        let allSame = (first != nil) && frames.dropFirst().allSatisfy { fingerprint($0) == first }
        staticJumpingCache[pack.id] = allSame
        return allSame
    }

    func updateSprite(
        bot: StageBotState,
        pack: LoadedPetPack,
        spriteSize: CGSize,
        screenCenterX: Double,
        screenBottomY: Double,
        visible: Bool,
        reduceMotion: Bool,
        now: Double,
        peekOffsetX: Double = 0.0,
        badgeImage: CGImage? = nil,
        badgeKey: String = "",
        preferredExtendedKey: String? = nil,
        facingMirrored: Bool = false,
        sessionCountBadgeImage: CGImage? = nil,
        sessionCountBadgeKey: String = "",
        secondaryMotion: StageSecondaryMotionProfile = .neutral,
        preResolvedFrame: (image: CGImage?, usedExtended: Bool)? = nil
    ) -> CGFloat {
        guard visible else {
            hideAll(animated: !reduceMotion)
            return 0.0
        }

        lastSpriteSize = spriteSize
        let padX = PetSpriteView.paddingX(for: spriteSize)
        let padBottom = PetSpriteView.paddingBottom(for: spriteSize)
        let padTop = PetSpriteView.paddingTop(for: spriteSize)
        let panelW = (spriteSize.width + padX * 2.0).rounded()
        let panelH = (spriteSize.height + padBottom + padTop).rounded()
        let panelOriginX = (CGFloat(screenCenterX + peekOffsetX) - padX - spriteSize.width * 0.5).rounded()
        let panelOriginY = (CGFloat(screenBottomY) - padBottom).rounded()
        let targetPetFrame = CGRect(x: panelOriginX, y: panelOriginY, width: panelW, height: panelH)

        if framesDiffer(targetPetFrame, lastPetFrame) {
            lastPetFrame = targetPetFrame
            petPanel.setFrame(targetPetFrame, display: false)
            spriteView.frame = NSRect(origin: .zero, size: targetPetFrame.size)
        }

        var hopOffset: CGFloat = 0.0
        var clickHopActive = false
        if !reduceMotion, let clickStart = bot.clickReactionStartedAt {
            let elapsed = now - clickStart
            if elapsed >= 0.0 && elapsed < StageStateMachine.clickHopDurationSec {
                let p = elapsed / StageStateMachine.clickHopDurationSec
                hopOffset = CGFloat(sin(p * .pi) * 13.0)
                clickHopActive = true
            }
        }

        // Static degenerate `jumping` pack fallback (e.g., `glm-v05-pixel` when no click hop is active).
        var staticJumpSquashX: CGFloat = 1.0
        var staticJumpSquashY: CGFloat = 1.0
        if !reduceMotion && bot.animation == .jumping && !bot.isDragging && !clickHopActive && isStaticJumpingPack(pack) {
            let cycle = (now - bot.phaseEnteredAt).truncatingRemainder(dividingBy: 0.56)
            let p = max(0.0, min(1.0, cycle / 0.56))
            if p < 0.72 {
                let arc = p / 0.72
                hopOffset += CGFloat(sin(arc * .pi) * 11.0)
            } else {
                let land = (p - 0.72) / 0.28
                let imp = sin(land * .pi)
                staticJumpSquashX = CGFloat(1.0 + 0.10 * imp)
                staticJumpSquashY = CGFloat(1.0 - 0.08 * imp)
            }
        }

        // Smooth foot-anchored easing across pose / extended-key / secondary motion transitions.
        let poseKey = "\(bot.animation.rawValue)|\(preferredExtendedKey ?? "")"
        let dtMotion = lastMotionUpdateAt > 0.0 ? max(0.016, min(0.20, now - lastMotionUpdateAt)) : 1.0
        lastMotionUpdateAt = now
        let poseChanged = !lastPoseKey.isEmpty && lastPoseKey != poseKey
        lastPoseKey = poseKey

        if reduceMotion || bot.isDragging {
            smoothedBobY = 0.0
            smoothedBreathX = 1.0
            smoothedBreathY = 1.0
            smoothedTiltRad = 0.0
        } else {
            let blend: CGFloat = poseChanged ? 0.35 : CGFloat(min(1.0, dtMotion * 11.0))
            let targetBob = CGFloat(secondaryMotion.bobY)
            let targetBX = CGFloat(secondaryMotion.breathScaleX)
            let targetBY = CGFloat(secondaryMotion.breathScaleY)
            let targetTilt = CGFloat(secondaryMotion.tiltRad)
            smoothedBobY += (targetBob - smoothedBobY) * blend
            smoothedBreathX += (targetBX - smoothedBreathX) * blend
            smoothedBreathY += (targetBY - smoothedBreathY) * blend
            smoothedTiltRad += (targetTilt - smoothedTiltRad) * blend
        }
        let totalHop = hopOffset + (reduceMotion ? 0.0 : smoothedBobY)

        // Velocity-damped drag tilt blended with subtle gentle sway
        var swayAngle: CGFloat = 0.0
        if bot.isDragging {
            if !reduceMotion {
                if let prevX = lastDragScreenX {
                    let dt = max(0.008, now - lastVelocityTimestamp)
                    let instVx = (screenCenterX - prevX) / dt
                    smoothedDragVelocityX = smoothedDragVelocityX * 0.72 + instVx * 0.28
                }
                lastDragScreenX = screenCenterX
                lastVelocityTimestamp = now
                let elapsed = now - (bot.dragStartedAt ?? now)
                let velocityTilt = max(-0.14, min(0.14, -smoothedDragVelocityX * 0.00022))
                let idleSway = sin(elapsed * 7.5) * 0.035
                swayAngle = CGFloat(max(-0.16, min(0.16, velocityTilt + idleSway)))
            }
        } else {
            lastDragScreenX = nil
            smoothedDragVelocityX = 0.0
        }

        // 0.18s landing squash & stretch upon drop, multiplied with smoothed breath scale.
        var squashX: CGFloat = staticJumpSquashX * smoothedBreathX
        var squashY: CGFloat = staticJumpSquashY * smoothedBreathY
        if !reduceMotion, let dropAt = bot.lastDropAt {
            let elapsed = now - dropAt
            if elapsed >= 0.0 && elapsed < StageStateMachine.landingSquashSec {
                let p = elapsed / StageStateMachine.landingSquashSec
                let impulse = sin(p * .pi) * exp(-p * 2.2)
                squashX *= CGFloat(1.0 + 0.14 * impulse)
                squashY *= CGFloat(1.0 - 0.12 * impulse)
            }
        }

        let sparkKind: String? = reduceMotion ? nil : secondaryMotion.sparkKind
        let sparkStep: Int = {
            guard let sparkKind else { return 0 }
            switch sparkKind {
            case "zzz": return Int(floor(now / 0.55)) % 4
            case "doze": return Int(floor(now / 0.70)) % 3
            case "proud": return Int(floor(now / 0.30)) % 3
            case "thought": return Int(floor(now / 0.45)) % 3
            case "collab_send", "collab_recv": return Int(floor(now / 0.25)) % 3
            default: return 0
            }
        }()

        // Quantize subtle transforms to prevent idle sub-pixel churn redraws.
        let renderSig = "\(pack.id)|\(bot.displayName)|\(bot.animation.rawValue)|\(preferredExtendedKey ?? "")|\(bot.frameIndex)|\(Int(spriteSize.width))x\(Int(spriteSize.height))|\(bot.isDragging)|\(facingMirrored)|\(badgeKey)|\(sessionCountBadgeKey)|\(Int((totalHop * 2.0).rounded()))|\(Int((swayAngle * 100).rounded()))|\(Int((squashX * 100).rounded()))|\(Int((squashY * 100).rounded()))|\(Int((smoothedTiltRad * 100).rounded()))|\(sparkKind ?? "")|\(sparkStep)"
        if renderSig != lastRenderSignature {
            lastRenderSignature = renderSig
            let resolved = preResolvedFrame ?? pack.frame(
                for: bot.animation,
                preferredExtendedKey: preferredExtendedKey,
                index: bot.frameIndex
            )
            spriteView.update(
                image: resolved.image,
                displayName: bot.displayName,
                spriteSize: spriteSize,
                isDragging: bot.isDragging,
                dragSwayAngle: swayAngle,
                hopOffsetY: totalHop,
                squashScaleX: squashX,
                squashScaleY: squashY,
                badgeImage: badgeImage,
                facingMirrored: facingMirrored,
                sessionCountBadgeImage: sessionCountBadgeImage,
                secondaryTiltRad: reduceMotion ? 0.0 : smoothedTiltRad,
                secondarySparkKind: sparkKind,
                secondarySparkStep: sparkStep
            )
        }

        if !isPetVisible {
            spriteView.displayIfNeeded()
            alphaAnimGeneration &+= 1
            let gen = alphaAnimGeneration
            if isFullscreenSuppressed || reduceMotion {
                recomputeEffectiveAlpha()
                petPanel.orderFrontRegardless()
            } else {
                let targetAlpha = targetPetAlpha()
                petPanel.alphaValue = 0.0
                petPanel.ignoresMouseEvents = isPreviewClickThrough || isOptionPassthrough
                petPanel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.12
                    petPanel.animator().alphaValue = targetAlpha
                }, completionHandler: { [weak self] in
                    guard let self, self.alphaAnimGeneration == gen, self.isPetVisible else { return }
                    self.recomputeEffectiveAlpha()
                })
            }
            isPetVisible = true
        }
        return hopOffset
    }

    /// Computes this pet's ideal bubble placement (including top-of-screen flip & inward edge bias)
    /// before cross-pet collision avoidance adjusts overlapping frames.
    func planBubblePlacement(
        bot: StageBotState,
        spriteSize: CGSize,
        screenCenterX: Double,
        screenBottomY: Double,
        hopOffset: CGFloat,
        language: StageLanguage,
        horizontalBias: BubbleHorizontalBias,
        screenFrames: [CGRect],
        isDark: Bool,
        reduceMotion: Bool,
        now: Double,
        cwdBasename: String? = nil,
        bubbleStyle: BubbleStyle = .orange
    ) -> PlannedBubblePlacement? {
        guard let bubble = bot.bubble,
              let metrics = bubbleRenderer.measureMetrics(
                bot: bot,
                language: language,
                isDark: isDark,
                isAsking: bubble.kind == .asking,
                isInteraction: bubble.kind == .interaction,
                cwdBasename: cwdBasename,
                bubbleStyle: bubbleStyle
              ) else {
            return nil
        }

        let panelSize = metrics.panelSize
        let targetScreen = PetGeometry.bestScreenFrame(
            for: CGPoint(x: screenCenterX, y: screenBottomY),
            frames: screenFrames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 900)] : screenFrames
        )

        // Bias bubble inward away from screen/window edge so wide-screen right-docked or mid-screen left-docked bubbles never clip
        let biasOffset: CGFloat = {
            switch horizontalBias {
            case .inwardLeft: return -panelSize.width * 0.28
            case .inwardRight: return panelSize.width * 0.28
            case .centered: return 0.0
            }
        }()

        let idealX = CGFloat(screenCenterX) - panelSize.width * 0.5 + biasOffset
        let clampedX = min(
            max(idealX, targetScreen.minX + 6.0),
            max(targetScreen.minX + 6.0, targetScreen.maxX - panelSize.width - 6.0)
        ).rounded()

        // Flip bubble below pet when dragged close to top edge of screen
        let aboveY = (CGFloat(screenBottomY) + spriteSize.height + 2.0 + hopOffset).rounded()
        let belowY = (CGFloat(screenBottomY) - panelSize.height - 2.0).rounded()
        let tailDirection: BubbleTailDirection
        let targetY: CGFloat
        if aboveY + panelSize.height > targetScreen.maxY - 6.0 && belowY >= targetScreen.minY + 4.0 {
            tailDirection = .up
            targetY = belowY
        } else {
            tailDirection = .down
            targetY = min(aboveY, max(targetScreen.minY + 4.0, targetScreen.maxY - panelSize.height - 4.0)).rounded()
        }

        let popInProgress: CGFloat = {
            if reduceMotion { return 1.0 }
            let elapsed = max(0.0, now - bubble.createdAt)
            return CGFloat(min(1.0, elapsed / StageStateMachine.bubblePopInSec))
        }()

        return PlannedBubblePlacement(
            botId: bot.botId,
            frame: CGRect(x: clampedX, y: targetY, width: panelSize.width, height: panelSize.height),
            screenCenterX: CGFloat(screenCenterX),
            tailDirection: tailDirection,
            targetScreen: targetScreen,
            popInProgress: popInProgress
        )
    }

    func applyBubblePlacement(
        _ plan: PlannedBubblePlacement?,
        bot: StageBotState,
        language: StageLanguage,
        isDark: Bool,
        cwdBasename: String? = nil,
        bubbleStyle: BubbleStyle = .orange
    ) {
        guard let plan else {
            hideBubble()
            return
        }

        let safeBasename = BubbleTextSanitizer.sanitizeBasename(
            cwdBasename,
            maxLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength
        )
        let tailOffset = plan.screenCenterX - plan.frame.midX
        let isAsking = bot.bubble?.kind == .asking
        let isInteraction = bot.bubble?.kind == .interaction
        guard let adjustedLayout = bubbleRenderer.computeSingleLayout(
            bot: bot,
            language: language,
            tailTipOffsetFromCenter: tailOffset,
            tailDirection: plan.tailDirection,
            isDark: isDark,
            popInProgress: plan.popInProgress,
            isAsking: isAsking,
            isInteraction: isInteraction,
            cwdBasename: safeBasename,
            bubbleStyle: bubbleStyle
        ) else {
            hideBubble()
            return
        }

        if framesDiffer(plan.frame, lastBubbleFrame) {
            lastBubbleFrame = plan.frame
            bubblePanel.setFrame(plan.frame, display: false)
            bubbleView.frame = NSRect(origin: .zero, size: plan.frame.size)
        }

        let alphaInt = Int((adjustedLayout.alpha * 100.0).rounded())
        let popInt = Int((adjustedLayout.popInProgress * 100.0).rounded())
        let bubbleSig = "\(bot.displayName)|\(safeBasename ?? "")|\(bot.accentColorHex)|\(bubbleStyle.rawValue)|\(adjustedLayout.bubbleKind.rawValue)|\(isAsking)|\(isInteraction)|\(adjustedLayout.tailDirection.rawValue)|\(isDark)|\(adjustedLayout.lines.joined(separator: "\n"))|\(alphaInt)|\(popInt)|\(Int(adjustedLayout.tailTipX))"
        if bubbleSig != lastBubbleSignature {
            lastBubbleSignature = bubbleSig
            bubbleView.update(layout: adjustedLayout)
        }

        if !isBubbleVisible {
            // Render synchronously before ordering front to eliminate first-frame flash
            bubbleView.displayIfNeeded()
            recomputeEffectiveAlpha()
            bubblePanel.orderFrontRegardless()
            isBubbleVisible = true
        }
    }

    func hideBubble() {
        if isBubbleVisible {
            bubblePanel.orderOut(nil)
            isBubbleVisible = false
        }
        if !lastBubbleSignature.isEmpty {
            lastBubbleSignature = ""
            bubbleView.update(layout: nil)
        }
    }

    func hideAll(animated: Bool = false) {
        hideBubble()
        if isPetVisible {
            isPetVisible = false
            alphaAnimGeneration &+= 1
            let gen = alphaAnimGeneration
            if animated && !isFullscreenSuppressed {
                let panel = petPanel
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.12
                    panel.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    guard let self, self.alphaAnimGeneration == gen, !self.isPetVisible else { return }
                    panel.orderOut(nil)
                    self.recomputeEffectiveAlpha()
                })
            } else {
                petPanel.orderOut(nil)
                recomputeEffectiveAlpha()
            }
        }
    }

    func close() {
        hideAll(animated: false)
        petPanel.close()
        bubblePanel.close()
    }

    private func framesDiffer(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) >= 0.5
            || abs(a.minY - b.minY) >= 0.5
            || abs(a.width - b.width) >= 0.5
            || abs(a.height - b.height) >= 0.5
    }
}
