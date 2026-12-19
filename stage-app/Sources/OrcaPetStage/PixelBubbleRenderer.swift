import AppKit
import CoreGraphics
import Foundation
import OrcaPetStageCore

enum BubbleTailDirection: String {
    case down
    case up
}

final class PixelBubbleRenderer {
    struct CachedMetrics {
        let lines: [String]
        let statusTag: String?
        let bubbleWidth: CGFloat
        let bubbleHeight: CGFloat
        let panelSize: CGSize
    }

    struct CacheKey: Hashable {
        let text: String
        let kind: BubbleKind
        let displayName: String
        let language: StageLanguage
        let isDark: Bool
    }

    struct SingleBubbleLayout {
        let bubbleRect: CGRect
        let panelSize: CGSize
        let tailTipX: CGFloat
        let tailDirection: BubbleTailDirection
        let headerText: String
        let accentColor: BotRGB
        let statusTag: String?
        let bubbleKind: BubbleKind
        let lines: [String]
        let alpha: CGFloat
        let isDark: Bool
        let popInProgress: CGFloat // 0...1
    }

    private struct BubblePalette {
        let ink: NSColor
        let bg: NSColor
        let innerShadow: NSColor
        let innerHighlight: NSColor
        let dropShadow: NSColor
        let headerText: NSColor
        let bodyText: NSColor
        let mutedTag: NSColor
        let waitingTag: NSColor
        let failedTag: NSColor

        static let light = BubblePalette(
            ink: NSColor(srgbRed: 0x26 / 255.0, green: 0x21 / 255.0, blue: 0x35 / 255.0, alpha: 1.0),
            bg: NSColor(srgbRed: 0xFF / 255.0, green: 0xFD / 255.0, blue: 0xF4 / 255.0, alpha: 0.96),
            innerShadow: NSColor(srgbRed: 0xEE / 255.0, green: 0xE5 / 255.0, blue: 0xD1 / 255.0, alpha: 0.94),
            innerHighlight: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.92),
            dropShadow: NSColor(srgbRed: 0x1A / 255.0, green: 0x14 / 255.0, blue: 0x28 / 255.0, alpha: 0.22),
            headerText: NSColor(srgbRed: 0x26 / 255.0, green: 0x21 / 255.0, blue: 0x35 / 255.0, alpha: 1.0),
            bodyText: NSColor(srgbRed: 0x22 / 255.0, green: 0x1D / 255.0, blue: 0x30 / 255.0, alpha: 1.0),
            mutedTag: NSColor(srgbRed: 0x6D / 255.0, green: 0x64 / 255.0, blue: 0x7E / 255.0, alpha: 1.0),
            waitingTag: NSColor(srgbRed: 0.68, green: 0.44, blue: 0.12, alpha: 1.0),
            failedTag: NSColor(srgbRed: 0.74, green: 0.22, blue: 0.26, alpha: 1.0)
        )

        static let dark = BubblePalette(
            ink: NSColor(srgbRed: 0x52 / 255.0, green: 0x4A / 255.0, blue: 0x6B / 255.0, alpha: 0.96),
            bg: NSColor(srgbRed: 0x2B / 255.0, green: 0x27 / 255.0, blue: 0x38 / 255.0, alpha: 0.92),
            innerShadow: NSColor(srgbRed: 0x1F / 255.0, green: 0x1C / 255.0, blue: 0x2A / 255.0, alpha: 0.92),
            innerHighlight: NSColor(srgbRed: 0x3E / 255.0, green: 0x38 / 255.0, blue: 0x52 / 255.0, alpha: 0.90),
            dropShadow: NSColor(srgbRed: 0x0A / 255.0, green: 0x08 / 255.0, blue: 0x12 / 255.0, alpha: 0.38),
            headerText: NSColor(srgbRed: 0xF2 / 255.0, green: 0xEC / 255.0, blue: 0xDF / 255.0, alpha: 1.0),
            bodyText: NSColor(srgbRed: 0xEA / 255.0, green: 0xE4 / 255.0, blue: 0xD7 / 255.0, alpha: 1.0),
            mutedTag: NSColor(srgbRed: 0xB3 / 255.0, green: 0xAB / 255.0, blue: 0xC2 / 255.0, alpha: 1.0),
            waitingTag: NSColor(srgbRed: 0xEB / 255.0, green: 0xBA / 255.0, blue: 0x66 / 255.0, alpha: 1.0),
            failedTag: NSColor(srgbRed: 0xF0 / 255.0, green: 0x7A / 255.0, blue: 0x82 / 255.0, alpha: 1.0)
        )
    }

    private let px: CGFloat = 2.0
    private let maxBubbleWidth: CGFloat = 256.0
    private let minBubbleWidth: CGFloat = 108.0
    private let horizontalPadding: CGFloat = 10.0
    private let topPadding: CGFloat = 7.0
    private let bottomPadding: CGFloat = 8.0
    private let tailHeight: CGFloat = 8.0
    private let maxLines: Int = 4
    private let outerMargin: CGFloat = 4.0

    private let headerFont = NSFont.systemFont(ofSize: 10.5, weight: .bold)
    private let tagFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
    private let bodyFont = NSFont.systemFont(ofSize: 12.0, weight: .medium)

    private var metricsCache: [CacheKey: CachedMetrics] = [:]
    private let maxCacheEntries: Int = 64

    static func isSystemDarkMode() -> Bool {
        let match = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .darkAqua
    }

    func measureMetrics(
        bot: StageBotState,
        language: StageLanguage,
        isDark: Bool
    ) -> CachedMetrics? {
        guard let bubble = bot.bubble, bubble.alpha > 0.01, !bubble.text.isEmpty else {
            return nil
        }

        let key = CacheKey(
            text: bubble.text,
            kind: bubble.kind,
            displayName: bot.displayName,
            language: language,
            isDark: isDark
        )
        if let cached = metricsCache[key] {
            return cached
        }

        let statusTag: String? = {
            switch bubble.kind {
            case .tts: return language == .zh ? "语音" : "Voice"
            case .waiting: return language == .zh ? "等待" : "Waiting"
            case .failed: return language == .zh ? "异常" : "Error"
            case .done, .chat: return nil
            }
        }()

        let maxTextWidth = maxBubbleWidth - horizontalPadding * 2 - px * 2
        let lines = wrapText(bubble.text, maxWidth: maxTextWidth)
        let bodyLineHeight: CGFloat = 16.5
        let headerHeight: CGFloat = 15.0

        // Account for gem badge (12pt) + header text + full " · <tag>" suffix
        var contentWidth: CGFloat = measureWidth(bot.displayName, font: headerFont) + 14.0
        if let tag = statusTag {
            contentWidth += measureWidth("· \(tag)", font: tagFont) + 8.0
        }
        for line in lines {
            contentWidth = max(contentWidth, measureWidth(line, font: bodyFont))
        }

        let rawWidth = contentWidth + horizontalPadding * 2 + px * 2
        let bubbleW = snapToGrid(min(max(rawWidth, minBubbleWidth), maxBubbleWidth))
        let bubbleH = snapToGrid(
            topPadding + bottomPadding + headerHeight + 3.0 + CGFloat(max(1, lines.count)) * bodyLineHeight + px * 2
        )

        let panelW = bubbleW + outerMargin * 2 + px
        let panelH = bubbleH + tailHeight + outerMargin * 2 + px

        let metrics = CachedMetrics(
            lines: lines,
            statusTag: statusTag,
            bubbleWidth: bubbleW,
            bubbleHeight: bubbleH,
            panelSize: CGSize(width: panelW, height: panelH)
        )
        if metricsCache.count >= maxCacheEntries {
            metricsCache.removeAll(keepingCapacity: true)
        }
        metricsCache[key] = metrics
        return metrics
    }

    func computeSingleLayout(
        bot: StageBotState,
        language: StageLanguage,
        tailTipOffsetFromCenter: CGFloat = 0.0,
        tailDirection: BubbleTailDirection = .down,
        isDark: Bool = PixelBubbleRenderer.isSystemDarkMode(),
        popInProgress: CGFloat = 1.0
    ) -> SingleBubbleLayout? {
        guard let bubble = bot.bubble, bubble.alpha > 0.01, !bubble.text.isEmpty,
              let metrics = measureMetrics(bot: bot, language: language, isDark: isDark) else {
            return nil
        }

        let accent = BotRGB(hexString: bot.accentColorHex) ?? RetroPalette.rgb(for: bot.botId)
        let bubbleY = tailDirection == .down ? (outerMargin + tailHeight) : outerMargin
        let rect = CGRect(
            x: outerMargin,
            y: bubbleY,
            width: metrics.bubbleWidth,
            height: metrics.bubbleHeight
        )

        let tailMinX = rect.minX + 14.0
        let tailMaxX = rect.maxX - 14.0
        let idealTailX = rect.midX + tailTipOffsetFromCenter
        let tailTipX = snapToGrid(min(max(idealTailX, tailMinX), max(tailMinX, tailMaxX)))

        return SingleBubbleLayout(
            bubbleRect: rect,
            panelSize: metrics.panelSize,
            tailTipX: tailTipX,
            tailDirection: tailDirection,
            headerText: bot.displayName,
            accentColor: accent,
            statusTag: metrics.statusTag,
            bubbleKind: bubble.kind,
            lines: metrics.lines,
            alpha: CGFloat(bubble.alpha),
            isDark: isDark,
            popInProgress: min(max(popInProgress, 0.0), 1.0)
        )
    }

    func draw(_ layout: SingleBubbleLayout, in ctx: CGContext) {
        let pal = layout.isDark ? BubblePalette.dark : BubblePalette.light

        ctx.saveGState()

        // Smooth 150ms elastic pop-in (rise + gentle scale)
        let progress = layout.popInProgress
        let popAlpha: CGFloat = progress < 1.0 ? min(1.0, progress * 1.45) : 1.0
        ctx.setAlpha(layout.alpha * popAlpha)

        if progress < 1.0 {
            let easeOut = 1.0 - pow(1.0 - progress, 3.0)
            let rise = (1.0 - easeOut) * (layout.tailDirection == .down ? -6.0 : 6.0)
            let scale = 0.94 + 0.06 * easeOut
            let cx = layout.bubbleRect.midX
            let cy = layout.bubbleRect.midY
            ctx.translateBy(x: cx, y: cy + rise)
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -cx, y: -cy)
        }

        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)

        let r = layout.bubbleRect
        let p = px

        drawSteppedBox(
            in: ctx,
            rect: r.offsetBy(dx: p, dy: -p),
            inset: 0,
            color: pal.dropShadow.cgColor
        )
        drawSteppedBox(in: ctx, rect: r, inset: 0, color: pal.ink.cgColor)
        drawSteppedBox(in: ctx, rect: r, inset: p, color: pal.bg.cgColor)

        ctx.setFillColor(pal.innerHighlight.cgColor)
        ctx.fill(CGRect(x: r.minX + p * 2, y: r.maxY - p * 2, width: r.width - p * 4, height: p))
        ctx.setFillColor(pal.innerShadow.cgColor)
        ctx.fill(CGRect(x: r.minX + p * 2, y: r.minY + p, width: r.width - p * 4, height: p))

        drawPixelTail(in: ctx, bubbleRect: r, tipX: layout.tailTipX, direction: layout.tailDirection, palette: pal)

        let accentCG = CGColor(
            srgbRed: layout.accentColor.r,
            green: layout.accentColor.g,
            blue: layout.accentColor.b,
            alpha: 1.0
        )
        let headerBaselineY = r.maxY - topPadding - p - 13.0
        let gemRect = CGRect(
            x: snapToGrid(r.minX + horizontalPadding + p),
            y: snapToGrid(headerBaselineY + 3.0),
            width: p * 3,
            height: p * 3
        )
        ctx.setFillColor(pal.ink.cgColor)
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
            .foregroundColor: pal.headerText
        ]
        let namePoint = NSPoint(x: gemRect.maxX + 6.0, y: headerBaselineY)
        let maxHeaderW = max(24.0, r.maxX - horizontalPadding - p - namePoint.x)
        let headerStr = truncateLine(layout.headerText, font: headerFont, maxWidth: maxHeaderW)
        (headerStr as NSString).draw(at: namePoint, withAttributes: nameAttrs)

        if let tag = layout.statusTag {
            let nameW = (headerStr as NSString).size(withAttributes: nameAttrs).width
            let tagColor: NSColor = {
                switch layout.bubbleKind {
                case .failed: return pal.failedTag
                case .waiting: return pal.waitingTag
                default: return pal.mutedTag
                }
            }()
            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: tagFont,
                .foregroundColor: tagColor
            ]
            let tagX = namePoint.x + nameW + 4.0
            let remainingTagW = r.maxX - horizontalPadding - p - tagX
            if remainingTagW > 18.0 {
                let tagText = truncateLine("· \(tag)", font: tagFont, maxWidth: remainingTagW)
                (tagText as NSString).draw(
                    at: NSPoint(x: tagX, y: headerBaselineY + 0.5),
                    withAttributes: tagAttrs
                )
            }
        }

        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: pal.bodyText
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

    private func drawPixelTail(
        in ctx: CGContext,
        bubbleRect r: CGRect,
        tipX: CGFloat,
        direction: BubbleTailDirection,
        palette pal: BubblePalette
    ) {
        let p = px
        let cx = snapToGrid(tipX)

        if direction == .down {
            ctx.setFillColor(pal.innerShadow.cgColor)
            ctx.fill(CGRect(x: cx - p * 2, y: r.minY, width: p * 4, height: p * 2))

            ctx.setFillColor(pal.ink.cgColor)
            ctx.fill(CGRect(x: cx - p * 3, y: r.minY - p, width: p, height: p))
            ctx.fill(CGRect(x: cx + p * 2, y: r.minY - p, width: p, height: p))
            ctx.setFillColor(pal.bg.cgColor)
            ctx.fill(CGRect(x: cx - p * 2, y: r.minY - p, width: p * 4, height: p))

            ctx.setFillColor(pal.ink.cgColor)
            ctx.fill(CGRect(x: cx - p * 2, y: r.minY - p * 2, width: p, height: p))
            ctx.fill(CGRect(x: cx + p, y: r.minY - p * 2, width: p, height: p))
            ctx.setFillColor(pal.bg.cgColor)
            ctx.fill(CGRect(x: cx - p, y: r.minY - p * 2, width: p * 2, height: p))

            ctx.setFillColor(pal.ink.cgColor)
            ctx.fill(CGRect(x: cx - p, y: r.minY - p * 3, width: p * 2, height: p))
        } else {
            // Upward tail when bubble flips below a pet near the top of the screen
            ctx.setFillColor(pal.innerHighlight.cgColor)
            ctx.fill(CGRect(x: cx - p * 2, y: r.maxY - p * 2, width: p * 4, height: p * 2))

            ctx.setFillColor(pal.ink.cgColor)
            ctx.fill(CGRect(x: cx - p * 3, y: r.maxY, width: p, height: p))
            ctx.fill(CGRect(x: cx + p * 2, y: r.maxY, width: p, height: p))
            ctx.setFillColor(pal.bg.cgColor)
            ctx.fill(CGRect(x: cx - p * 2, y: r.maxY, width: p * 4, height: p))

            ctx.setFillColor(pal.ink.cgColor)
            ctx.fill(CGRect(x: cx - p * 2, y: r.maxY + p, width: p, height: p))
            ctx.fill(CGRect(x: cx + p, y: r.maxY + p, width: p, height: p))
            ctx.setFillColor(pal.bg.cgColor)
            ctx.fill(CGRect(x: cx - p, y: r.maxY + p, width: p * 2, height: p))

            ctx.setFillColor(pal.ink.cgColor)
            ctx.fill(CGRect(x: cx - p, y: r.maxY + p * 2, width: p * 2, height: p))
        }
    }

    private func snapToGrid(_ value: CGFloat) -> CGFloat {
        (value / px).rounded() * px
    }

    private func measureWidth(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    private func truncateLine(_ text: String, font: NSFont, maxWidth: CGFloat) -> String {
        guard measureWidth(text, font: font) > maxWidth else { return text }
        var out = text
        while !out.isEmpty && measureWidth(out + "…", font: font) > maxWidth {
            out.removeLast()
        }
        return out + "…"
    }

    /// Supports explicit `\n` line breaks, word-aware wrapping for Latin/English words, and character wrapping for CJK.
    private func wrapText(_ text: String, maxWidth: CGFloat) -> [String] {
        var lines: [String] = []
        let paragraphs = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        func appendLine(_ line: String) -> Bool {
            lines.append(line)
            if lines.count > maxLines {
                lines.removeLast()
                var last = lines.removeLast()
                while !last.isEmpty && measureWidth(last + "…", font: bodyFont) > maxWidth {
                    last.removeLast()
                }
                lines.append(last + "…")
                return false
            }
            return true
        }

        for paragraph in paragraphs {
            let trimmedPara = paragraph.trimmingCharacters(in: .whitespaces)
            if trimmedPara.isEmpty { continue }

            // Tokenize into whitespace-separated words for Latin/ASCII, while splitting CJK characters individually
            let tokens = tokenizeForWrap(trimmedPara)
            var current = ""

            for token in tokens {
                let candidate = current + token
                if measureWidth(candidate, font: bodyFont) <= maxWidth {
                    current = candidate
                    continue
                }

                if !current.isEmpty {
                    let flushed = current.trimmingCharacters(in: .whitespaces)
                    if !flushed.isEmpty {
                        if !appendLine(flushed) { return lines }
                    }
                    current = ""
                }

                let cleanToken = token.trimmingCharacters(in: .whitespaces)
                if cleanToken.isEmpty { continue }

                if measureWidth(cleanToken, font: bodyFont) <= maxWidth {
                    current = cleanToken
                } else {
                    // Single token wider than maxWidth: fall back to character-level split
                    var chunk = ""
                    for ch in cleanToken {
                        let next = chunk + String(ch)
                        if measureWidth(next, font: bodyFont) <= maxWidth || chunk.isEmpty {
                            chunk = next
                        } else {
                            if !appendLine(chunk) { return lines }
                            chunk = String(ch)
                        }
                    }
                    current = chunk
                }
            }

            let tail = current.trimmingCharacters(in: .whitespaces)
            if !tail.isEmpty {
                if !appendLine(tail) { return lines }
            }
        }

        return lines.isEmpty ? [text] : lines
    }

    private func tokenizeForWrap(_ text: String) -> [String] {
        var tokens: [String] = []
        var latinBuffer = ""

        func flushLatin() {
            if !latinBuffer.isEmpty {
                tokens.append(latinBuffer)
                latinBuffer = ""
            }
        }

        for ch in text {
            if ch == " " {
                flushLatin()
                tokens.append(" ")
            } else if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "'" || ch == "-" || ch == "." || ch == "_" || ch == "/") {
                latinBuffer.append(ch)
            } else {
                flushLatin()
                tokens.append(String(ch))
            }
        }
        flushLatin()
        return tokens
    }
}
