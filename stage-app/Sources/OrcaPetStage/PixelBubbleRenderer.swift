import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

final class PixelBubbleRenderer {
    struct LayoutBubble {
        let bot: StageBotState
        let rect: CGRect
        let tailTipX: CGFloat
        let headerText: String
        let accentColor: BotRGB
        let statusTag: String?
        let lines: [String]
        let alpha: CGFloat
    }

    private let px: CGFloat = 2.0
    private let maxBubbleWidth: CGFloat = 252.0
    private let minBubbleWidth: CGFloat = 112.0
    private let horizontalPadding: CGFloat = 10.0
    private let verticalPadding: CGFloat = 7.0
    private let tailHeight: CGFloat = 8.0
    private let maxLines: Int = 4

    private let headerFont = NSFont.systemFont(ofSize: 10.5, weight: .bold)
    private let tagFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
    private let bodyFont = NSFont.systemFont(ofSize: 12.0, weight: .medium)

    private let inkColor = NSColor(calibratedRed: 0x26 / 255.0, green: 0x21 / 255.0, blue: 0x35 / 255.0, alpha: 1.0)
    private let bgColor = NSColor(calibratedRed: 0xFF / 255.0, green: 0xFD / 255.0, blue: 0xF4 / 255.0, alpha: 0.98)
    private let innerShadowColor = NSColor(calibratedRed: 0xEE / 255.0, green: 0xE5 / 255.0, blue: 0xD1 / 255.0, alpha: 0.95)
    private let innerHighlightColor = NSColor(calibratedRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.95)
    private let dropShadowColor = NSColor(calibratedRed: 0x1A / 255.0, green: 0x14 / 255.0, blue: 0x28 / 255.0, alpha: 0.24)
    private let bodyTextColor = NSColor(calibratedRed: 0x22 / 255.0, green: 0x1D / 255.0, blue: 0x30 / 255.0, alpha: 1.0)
    private let mutedTagColor = NSColor(calibratedRed: 0x6D / 255.0, green: 0x64 / 255.0, blue: 0x7E / 255.0, alpha: 1.0)

    func computeLayouts(
        bots: [StageBotState],
        stageBounds: CGRect,
        spriteHeight: CGFloat,
        language: StageLanguage
    ) -> [LayoutBubble] {
        var placedRects: [CGRect] = []
        var layouts: [LayoutBubble] = []

        for bot in bots {
            guard let bubble = bot.bubble, bubble.alpha > 0.01, !bubble.text.isEmpty else { continue }
            let headerText = bot.displayName
            let accent = BotRGB(hexString: bot.accentColorHex) ?? RetroPalette.rgb(for: bot.botId)
            let statusTag: String? = {
                switch bubble.kind {
                case .tts: return language == .zh ? "语音" : "Voice"
                case .waiting: return language == .zh ? "等待" : "Waiting"
                case .failed: return language == .zh ? "异常" : "Error"
                case .done: return nil
                }
            }()

            let maxTextWidth = maxBubbleWidth - horizontalPadding * 2 - px * 2
            let lines = wrapText(bubble.text, maxWidth: maxTextWidth)
            let bodyLineHeight: CGFloat = 16.5
            let headerHeight: CGFloat = 15.0

            var contentWidth: CGFloat = measureWidth(headerText, font: headerFont) + 12.0
            if let tag = statusTag {
                contentWidth += measureWidth(tag, font: tagFont) + 12.0
            }
            for line in lines {
                contentWidth = max(contentWidth, measureWidth(line, font: bodyFont))
            }

            let rawWidth = contentWidth + horizontalPadding * 2 + px * 2
            let bubbleW = snapToGrid(min(max(rawWidth, minBubbleWidth), min(maxBubbleWidth, stageBounds.width - 16.0)))
            let bubbleH = snapToGrid(
                verticalPadding * 2 + headerHeight + 3.0 + CGFloat(max(1, lines.count)) * bodyLineHeight + px * 2
            )

            let edgeMargin: CGFloat = 8.0
            let idealX = CGFloat(bot.x) - bubbleW * 0.5
            let clampedX = snapToGrid(min(max(idealX, edgeMargin), max(edgeMargin, stageBounds.width - bubbleW - edgeMargin)))

            let baseBottomY = snapToGrid(spriteHeight + tailHeight + 2.0)
            let maxBottomY = max(baseBottomY, snapToGrid(stageBounds.height - bubbleH - 4.0))

            var rect = CGRect(x: clampedX, y: min(baseBottomY, maxBottomY), width: bubbleW, height: bubbleH)

            for prev in placedRects {
                if rect.insetBy(dx: -4, dy: -2).intersects(prev) {
                    let liftedY = snapToGrid(min(maxBottomY, prev.maxY + 6.0))
                    if liftedY > rect.minY {
                        rect.origin.y = liftedY
                    }
                }
            }

            placedRects.append(rect)

            let tailMinX = rect.minX + 14.0
            let tailMaxX = rect.maxX - 14.0
            let tailTipX = snapToGrid(min(max(CGFloat(bot.x), tailMinX), max(tailMinX, tailMaxX)))

            layouts.append(LayoutBubble(
                bot: bot,
                rect: rect,
                tailTipX: tailTipX,
                headerText: headerText,
                accentColor: accent,
                statusTag: statusTag,
                lines: lines,
                alpha: CGFloat(bubble.alpha)
            ))
        }

        return layouts
    }

    func draw(_ layout: LayoutBubble, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setAlpha(layout.alpha)
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)

        let r = layout.rect
        let p = px

        drawSteppedBox(
            in: ctx,
            rect: r.offsetBy(dx: p, dy: -p),
            inset: 0,
            color: dropShadowColor.cgColor
        )
        drawSteppedBox(in: ctx, rect: r, inset: 0, color: inkColor.cgColor)
        drawSteppedBox(in: ctx, rect: r, inset: p, color: bgColor.cgColor)

        ctx.setFillColor(innerHighlightColor.cgColor)
        ctx.fill(CGRect(x: r.minX + p * 2, y: r.maxY - p * 2, width: r.width - p * 4, height: p))
        ctx.setFillColor(innerShadowColor.cgColor)
        ctx.fill(CGRect(x: r.minX + p * 2, y: r.minY + p, width: r.width - p * 4, height: p))

        drawPixelTail(in: ctx, bubbleRect: r, tipX: layout.tailTipX)

        let accentCG = CGColor(
            srgbRed: layout.accentColor.r,
            green: layout.accentColor.g,
            blue: layout.accentColor.b,
            alpha: 1.0
        )
        let headerBaselineY = r.maxY - verticalPadding - p - 13.0
        let gemRect = CGRect(
            x: snapToGrid(r.minX + horizontalPadding + p),
            y: snapToGrid(headerBaselineY + 3.0),
            width: p * 3,
            height: p * 3
        )
        ctx.setFillColor(inkColor.cgColor)
        ctx.fill(gemRect.insetBy(dx: -1.0, dy: -1.0))
        ctx.setFillColor(accentCG)
        ctx.fill(gemRect)

        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let nameAttrs: [NSAttributedString.Key: Any] = [
            .font: headerFont,
            .foregroundColor: inkColor
        ]
        let namePoint = NSPoint(x: gemRect.maxX + 6.0, y: headerBaselineY)
        (layout.headerText as NSString).draw(at: namePoint, withAttributes: nameAttrs)

        if let tag = layout.statusTag {
            let nameW = (layout.headerText as NSString).size(withAttributes: nameAttrs).width
            let tagColor: NSColor = {
                switch layout.bot.bubble?.kind {
                case .failed:
                    return NSColor(calibratedRed: 0.72, green: 0.22, blue: 0.26, alpha: 1.0)
                case .waiting:
                    return NSColor(calibratedRed: 0.68, green: 0.44, blue: 0.12, alpha: 1.0)
                default:
                    return mutedTagColor
                }
            }()
            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: tagFont,
                .foregroundColor: tagColor
            ]
            ("· \(tag)" as NSString).draw(
                at: NSPoint(x: namePoint.x + nameW + 4.0, y: headerBaselineY + 0.5),
                withAttributes: tagAttrs
            )
        }

        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: bodyTextColor
        ]
        let lineHeight: CGFloat = 16.5
        let firstLineY = headerBaselineY - lineHeight - 2.0
        for (idx, line) in layout.lines.enumerated() {
            let y = firstLineY - CGFloat(idx) * lineHeight
            (line as NSString).draw(
                at: NSPoint(x: r.minX + horizontalPadding + p, y: y),
                withAttributes: bodyAttrs
            )
        }

        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }

    private func drawSteppedBox(in ctx: CGContext, rect: CGRect, inset: CGFloat, color: CGColor) {
        let r = rect.insetBy(dx: inset, dy: inset)
        guard r.width > px * 2, r.height > px * 2 else { return }
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: r.minX, y: r.minY + px, width: r.width, height: r.height - px * 2))
        ctx.fill(CGRect(x: r.minX + px, y: r.minY, width: r.width - px * 2, height: r.height))
    }

    private func drawPixelTail(in ctx: CGContext, bubbleRect r: CGRect, tipX: CGFloat) {
        let p = px
        let cx = snapToGrid(tipX)

        ctx.setFillColor(innerShadowColor.cgColor)
        ctx.fill(CGRect(x: cx - p * 2, y: r.minY, width: p * 4, height: p * 2))

        ctx.setFillColor(inkColor.cgColor)
        ctx.fill(CGRect(x: cx - p * 3, y: r.minY - p, width: p, height: p))
        ctx.fill(CGRect(x: cx + p * 2, y: r.minY - p, width: p, height: p))
        ctx.setFillColor(bgColor.cgColor)
        ctx.fill(CGRect(x: cx - p * 2, y: r.minY - p, width: p * 4, height: p))

        ctx.setFillColor(inkColor.cgColor)
        ctx.fill(CGRect(x: cx - p * 2, y: r.minY - p * 2, width: p, height: p))
        ctx.fill(CGRect(x: cx + p, y: r.minY - p * 2, width: p, height: p))
        ctx.setFillColor(bgColor.cgColor)
        ctx.fill(CGRect(x: cx - p, y: r.minY - p * 2, width: p * 2, height: p))

        ctx.setFillColor(inkColor.cgColor)
        ctx.fill(CGRect(x: cx - p, y: r.minY - p * 3, width: p * 2, height: p))
    }

    private func snapToGrid(_ value: CGFloat) -> CGFloat {
        (value / px).rounded() * px
    }

    private func measureWidth(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    private func wrapText(_ text: String, maxWidth: CGFloat) -> [String] {
        var lines: [String] = []
        var current = ""
        let chars = Array(text)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            let candidate = current + String(ch)
            if measureWidth(candidate, font: bodyFont) <= maxWidth || current.isEmpty {
                current = candidate
                i += 1
            } else {
                lines.append(current)
                if lines.count >= maxLines {
                    var last = lines.removeLast()
                    while !last.isEmpty && measureWidth(last + "…", font: bodyFont) > maxWidth {
                        last.removeLast()
                    }
                    lines.append(last + "…")
                    return lines
                }
                current = ""
            }
        }

        if !current.isEmpty {
            lines.append(current)
        }
        return lines
    }
}
