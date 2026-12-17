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
final class BubblePanel: NSPanel {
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
    func petViewDidClick(_ view: PetSpriteView)
    func petViewMenuItems(_ view: PetSpriteView) -> [PetContextMenuItem]
    func petView(_ view: PetSpriteView, didSelectMenuAction action: PetContextMenuAction)
    func petView(_ view: PetSpriteView, didChangeMenuOpen open: Bool)
}

final class PetSpriteView: NSView {
    static let paddingX: CGFloat = 10.0
    static let paddingBottom: CGFloat = 6.0
    static let paddingTop: CGFloat = 18.0

    let botId: String
    weak var delegate: PetSpriteViewDelegate?

    private var currentImage: CGImage?
    private var spriteSize: CGSize = CGSize(width: 96, height: 104)
    private var isDraggingVisual: Bool = false
    private var dragSwayAngle: CGFloat = 0.0
    private var hopOffsetY: CGFloat = 0.0
    private var dragTracker = DragInteractionTracker(thresholdPt: 5.0)
    private var trackingArea: NSTrackingArea?
    private var menuActionsByTag: [Int: PetContextMenuAction] = [:]

    init(botId: String, frame: NSRect) {
        self.botId = botId
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point) else { return nil }
        // Accept pointer inside sprite footprint (slightly inset horizontally so corners stay click-through)
        let hitRect = CGRect(
            x: Self.paddingX + spriteSize.width * 0.12,
            y: Self.paddingBottom,
            width: spriteSize.width * 0.76,
            height: spriteSize.height * 0.94
        )
        return hitRect.contains(point) ? self : nil
    }

    func update(
        image: CGImage?,
        spriteSize: CGSize,
        isDragging: Bool,
        dragSwayAngle: CGFloat,
        hopOffsetY: CGFloat
    ) {
        self.currentImage = image
        self.spriteSize = spriteSize
        self.isDraggingVisual = isDragging
        self.dragSwayAngle = dragSwayAngle
        self.hopOffsetY = hopOffsetY
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        guard let image = currentImage else { return }

        ctx.saveGState()
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)

        let baseRect = CGRect(
            x: Self.paddingX,
            y: Self.paddingBottom + hopOffsetY,
            width: spriteSize.width,
            height: spriteSize.height
        )

        if isDraggingVisual {
            // Subtle floating drop shadow while lifted
            let shadowRect = CGRect(
                x: baseRect.midX - spriteSize.width * 0.24,
                y: Self.paddingBottom,
                width: spriteSize.width * 0.48,
                height: 6.0
            )
            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.10, blue: 0.18, alpha: 0.22))
            ctx.fillEllipse(in: shadowRect)

            let liftedRect = baseRect.offsetBy(dx: 0.0, dy: 5.0)
            let pivot = CGPoint(x: liftedRect.midX, y: liftedRect.maxY - spriteSize.height * 0.25)
            ctx.translateBy(x: pivot.x, y: pivot.y)
            ctx.rotate(by: dragSwayAngle)
            ctx.scaleBy(x: 1.05, y: 1.05)
            ctx.translateBy(x: -pivot.x, y: -pivot.y)
            ctx.draw(image, in: liftedRect)
        } else {
            ctx.draw(image, in: baseRect)
        }

        ctx.restoreGState()
    }

    // MARK: - Mouse & Context Menu Events

    override func mouseEntered(with event: NSEvent) {
        delegate?.petView(self, didChangeHover: true)
    }

    override func mouseExited(with event: NSEvent) {
        delegate?.petView(self, didChangeHover: false)
    }

    override func mouseDown(with event: NSEvent) {
        guard let win = window else { return }
        let petOrigin = petScreenCenterBottom(for: win.frame)
        dragTracker.begin(mouseLocation: NSEvent.mouseLocation, petOrigin: petOrigin)
    }

    override func mouseDragged(with event: NSEvent) {
        let wasDragging = dragTracker.hasExceededThreshold
        let update = dragTracker.move(mouseLocation: NSEvent.mouseLocation)
        guard update.isDragging else { return }
        if !wasDragging {
            delegate?.petView(self, didBeginDragAtScreenCenter: update.origin)
        } else {
            delegate?.petView(self, didDragToScreenCenter: update.origin)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let outcome = dragTracker.end(mouseLocation: NSEvent.mouseLocation)
        switch outcome {
        case .click:
            delegate?.petViewDidClick(self)
        case .dropped(let origin):
            delegate?.petView(self, didDropAtScreenCenter: origin)
        case .none:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        dragTracker.cancel()
        guard let delegate else { return }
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

        delegate.petView(self, didChangeMenuOpen: true)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        delegate.petView(self, didChangeMenuOpen: false)
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        guard let action = menuActionsByTag[sender.tag] else { return }
        delegate?.petView(self, didSelectMenuAction: action)
    }

    private func petScreenCenterBottom(for windowFrame: NSRect) -> CGPoint {
        CGPoint(
            x: windowFrame.minX + Self.paddingX + spriteSize.width * 0.5,
            y: windowFrame.minY + Self.paddingBottom
        )
    }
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
    private var lastPetFrame: CGRect = .zero
    private var lastBubbleFrame: CGRect = .zero
    private var lastRenderSignature: String = ""
    private var lastBubbleSignature: String = ""

    init(botId: String, initialSize: CGSize, delegate: PetSpriteViewDelegate) {
        self.botId = botId
        let panelW = initialSize.width + PetSpriteView.paddingX * 2.0
        let panelH = initialSize.height + PetSpriteView.paddingBottom + PetSpriteView.paddingTop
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

    func update(
        bot: StageBotState,
        pack: LoadedPetPack,
        spriteSize: CGSize,
        screenCenterX: Double,
        screenBottomY: Double,
        visible: Bool,
        language: StageLanguage,
        screenFrames: [CGRect],
        now: Double
    ) {
        guard visible else {
            hideAll()
            return
        }

        let panelW = (spriteSize.width + PetSpriteView.paddingX * 2.0).rounded()
        let panelH = (spriteSize.height + PetSpriteView.paddingBottom + PetSpriteView.paddingTop).rounded()
        let panelOriginX = (CGFloat(screenCenterX) - PetSpriteView.paddingX - spriteSize.width * 0.5).rounded()
        let panelOriginY = (CGFloat(screenBottomY) - PetSpriteView.paddingBottom).rounded()
        let targetPetFrame = CGRect(x: panelOriginX, y: panelOriginY, width: panelW, height: panelH)

        if framesDiffer(targetPetFrame, lastPetFrame) {
            lastPetFrame = targetPetFrame
            petPanel.setFrame(targetPetFrame, display: false)
            spriteView.frame = NSRect(origin: .zero, size: targetPetFrame.size)
        }

        var hopOffset: CGFloat = 0.0
        if let clickStart = bot.clickReactionStartedAt {
            let elapsed = now - clickStart
            if elapsed >= 0.0 && elapsed < StageStateMachine.clickHopDurationSec {
                let p = elapsed / StageStateMachine.clickHopDurationSec
                hopOffset = CGFloat(sin(p * .pi) * 13.0)
            }
        }

        var swayAngle: CGFloat = 0.0
        if bot.isDragging {
            let elapsed = now - (bot.dragStartedAt ?? now)
            swayAngle = CGFloat(sin(elapsed * 9.5) * 0.075)
        }

        let renderSig = "\(pack.id)|\(bot.animation.rawValue)|\(bot.frameIndex)|\(Int(spriteSize.width))x\(Int(spriteSize.height))|\(bot.isDragging)|\(Int((hopOffset * 10).rounded()))|\(Int((swayAngle * 100).rounded()))"
        if renderSig != lastRenderSignature {
            lastRenderSignature = renderSig
            let img = pack.frame(for: bot.animation, index: bot.frameIndex)
            spriteView.update(
                image: img,
                spriteSize: spriteSize,
                isDragging: bot.isDragging,
                dragSwayAngle: swayAngle,
                hopOffsetY: hopOffset
            )
        }

        if !isPetVisible {
            petPanel.orderFrontRegardless()
            isPetVisible = true
        }

        // Synchronized independent click-through bubble panel above this pet
        if let baseLayout = bubbleRenderer.computeSingleLayout(bot: bot, language: language) {
            let panelSize = baseLayout.panelSize
            let targetScreen = PetGeometry.bestScreenFrame(
                for: CGPoint(x: screenCenterX, y: screenBottomY),
                frames: screenFrames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 900)] : screenFrames
            )

            let idealX = CGFloat(screenCenterX) - panelSize.width * 0.5
            let clampedX = min(
                max(idealX, targetScreen.minX + 6.0),
                max(targetScreen.minX + 6.0, targetScreen.maxX - panelSize.width - 6.0)
            ).rounded()

            var targetY = (CGFloat(screenBottomY) + spriteSize.height + 2.0 + hopOffset).rounded()
            if targetY + panelSize.height > targetScreen.maxY - 4.0 {
                targetY = max(targetScreen.minY + 4.0, targetScreen.maxY - panelSize.height - 4.0).rounded()
            }

            let targetBubbleFrame = CGRect(x: clampedX, y: targetY, width: panelSize.width, height: panelSize.height)
            let tailOffset = CGFloat(screenCenterX) - targetBubbleFrame.midX
            let adjustedLayout = bubbleRenderer.computeSingleLayout(
                bot: bot,
                language: language,
                tailTipOffsetFromCenter: tailOffset
            ) ?? baseLayout

            if framesDiffer(targetBubbleFrame, lastBubbleFrame) {
                lastBubbleFrame = targetBubbleFrame
                bubblePanel.setFrame(targetBubbleFrame, display: false)
                bubbleView.frame = NSRect(origin: .zero, size: targetBubbleFrame.size)
            }

            let alphaInt = Int((adjustedLayout.alpha * 100.0).rounded())
            let bubbleSig = "\(bot.displayName)|\(bot.accentColorHex)|\(adjustedLayout.bubbleKind.rawValue)|\(adjustedLayout.lines.joined(separator: "\n"))|\(alphaInt)|\(Int(adjustedLayout.tailTipX))"
            if bubbleSig != lastBubbleSignature {
                lastBubbleSignature = bubbleSig
                bubbleView.update(layout: adjustedLayout)
            }

            if !isBubbleVisible {
                bubblePanel.orderFrontRegardless()
                isBubbleVisible = true
            }
        } else {
            hideBubble()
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

    func hideAll() {
        hideBubble()
        if isPetVisible {
            petPanel.orderOut(nil)
            isPetVisible = false
        }
    }

    func close() {
        hideAll()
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
