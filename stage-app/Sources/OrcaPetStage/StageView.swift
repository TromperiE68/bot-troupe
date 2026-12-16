import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

final class StageView: NSView {
    private var snapshotBots: [StageBotState] = []
    private var spriteWidth: CGFloat = 96.0
    private var spriteHeight: CGFloat = 104.0
    private var language: StageLanguage = .en
    private let packProvider: (StageBotState) -> LoadedPetPack
    private let bubbleRenderer = PixelBubbleRenderer()

    init(frame frameRect: NSRect, packProvider: @escaping (StageBotState) -> LoadedPetPack) {
        self.packProvider = packProvider
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { false }

    func update(bots: [StageBotState], spriteWidth: Double, spriteHeight: Double, language: StageLanguage) {
        self.snapshotBots = bots
        self.spriteWidth = CGFloat(spriteWidth)
        self.spriteHeight = CGFloat(spriteHeight)
        self.language = language
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        guard !snapshotBots.isEmpty else { return }

        // 1. Draw all pixel sprites with strict Nearest-Neighbor & no antialiasing
        ctx.saveGState()
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)
        ctx.clip(to: bounds)

        for bot in snapshotBots {
            let pack = packProvider(bot)
            guard let frameImage = pack.frame(for: bot.animation, index: bot.frameIndex) else {
                continue
            }
            let drawRect = CGRect(
                x: floor(CGFloat(bot.x) - spriteWidth * 0.5),
                y: 0.0,
                width: spriteWidth,
                height: spriteHeight
            )
            if drawRect.maxX < -4.0 || drawRect.minX > bounds.width + 4.0 {
                continue
            }
            ctx.draw(frameImage, in: drawRect)
        }
        ctx.restoreGState()

        // 2. Draw retro pixel message clouds above sprites
        let layouts = bubbleRenderer.computeLayouts(
            bots: snapshotBots,
            stageBounds: bounds,
            spriteHeight: spriteHeight,
            language: language
        )
        for layout in layouts {
            bubbleRenderer.draw(layout, in: ctx)
        }
    }
}
