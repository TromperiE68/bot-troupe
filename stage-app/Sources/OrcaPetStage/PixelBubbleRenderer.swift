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
        let cwdBasename: String?
        let language: StageLanguage
        let isDark: Bool
        let isAsking: Bool
        let isInteraction: Bool
    }

    struct SingleBubbleLayout {
        let bubbleRect: CGRect
        let panelSize: CGSize
        let tailTipX: CGFloat
        let tailDirection: BubbleTailDirection
        let headerText: String
        let sanitizedBasename: String?
        let accentColor: BotRGB
        let statusTag: String?
        let bubbleKind: BubbleKind
        let lines: [String]
        let alpha: CGFloat
        let isDark: Bool
        let popInProgress: CGFloat // 0...1
        let isAsking: Bool
        let isInteraction: Bool

        init(
            bubbleRect: CGRect,
            panelSize: CGSize,
            tailTipX: CGFloat,
            tailDirection: BubbleTailDirection,
            headerText: String,
            cwdBasename: String? = nil,
            accentColor: BotRGB,
            statusTag: String?,
            bubbleKind: BubbleKind,
            lines: [String],
            alpha: CGFloat,
            isDark: Bool,
            popInProgress: CGFloat,
            isAsking: Bool = false,
            isInteraction: Bool = false
        ) {
            self.bubbleRect = bubbleRect
            self.panelSize = panelSize
            self.tailTipX = tailTipX
            self.tailDirection = tailDirection
            self.headerText = BubbleTextSanitizer.sanitizeDisplayText(
                headerText,
                maxLength: StageProtocol.maxDisplayNameLength,
                preserveNewlines: false
            )
            // Enforce strict basename-only sanitation so full paths can never reach the renderer.
            self.sanitizedBasename = BubbleTextSanitizer.sanitizeBasename(
                cwdBasename,
                maxLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength
            )
            self.accentColor = accentColor
            self.statusTag = statusTag
            self.bubbleKind = bubbleKind
            self.lines = lines
            self.alpha = alpha
            self.isDark = isDark
            self.popInProgress = popInProgress
            self.isAsking = isAsking
            self.isInteraction = isInteraction
        }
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
        let accentStripe: NSColor?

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
            failedTag: NSColor(srgbRed: 0.74, green: 0.22, blue: 0.26, alpha: 1.0),
            accentStripe: nil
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
            failedTag: NSColor(srgbRed: 0xF0 / 255.0, green: 0x7A / 255.0, blue: 0x82 / 255.0, alpha: 1.0),
            accentStripe: nil
        )

        static let askingLight = BubblePalette(
            ink: NSColor(srgbRed: 0xC4 / 255.0, green: 0x73 / 255.0, blue: 0x0A / 255.0, alpha: 1.0),
            bg: NSColor(srgbRed: 0xFF / 255.0, green: 0xF8 / 255.0, blue: 0xE6 / 255.0, alpha: 0.98),
            innerShadow: NSColor(srgbRed: 0xEB / 255.0, green: 0xD2 / 255.0, blue: 0x9B / 255.0, alpha: 0.95),
            innerHighlight: NSColor(srgbRed: 0xFF / 255.0, green: 0xE6 / 255.0, blue: 0xA3 / 255.0, alpha: 0.95),
            dropShadow: NSColor(srgbRed: 0x45 / 255.0, green: 0x28 / 255.0, blue: 0x05 / 255.0, alpha: 0.24),
            headerText: NSColor(srgbRed: 0x4A / 255.0, green: 0x2B / 255.0, blue: 0x05 / 255.0, alpha: 1.0),
            bodyText: NSColor(srgbRed: 0x2D / 255.0, green: 0x1B / 255.0, blue: 0x06 / 255.0, alpha: 1.0),
            mutedTag: NSColor(srgbRed: 0xB2 / 255.0, green: 0x5E / 255.0, blue: 0x00 / 255.0, alpha: 1.0),
            waitingTag: NSColor(srgbRed: 0xB2 / 255.0, green: 0x5E / 255.0, blue: 0x00 / 255.0, alpha: 1.0),
            failedTag: NSColor(srgbRed: 0.74, green: 0.22, blue: 0.26, alpha: 1.0),
            accentStripe: NSColor(srgbRed: 0xE8 / 255.0, green: 0x92 / 255.0, blue: 0x16 / 255.0, alpha: 1.0)
        )

        static let askingDark = BubblePalette(
            ink: NSColor(srgbRed: 0xE8 / 255.0, green: 0xA6 / 255.0, blue: 0x3A / 255.0, alpha: 0.98),
            bg: NSColor(srgbRed: 0x35 / 255.0, green: 0x28 / 255.0, blue: 0x17 / 255.0, alpha: 0.96),
            innerShadow: NSColor(srgbRed: 0x24 / 255.0, green: 0x1A / 255.0, blue: 0x0E / 255.0, alpha: 0.94),
            innerHighlight: NSColor(srgbRed: 0x5C / 255.0, green: 0x43 / 255.0, blue: 0x21 / 255.0, alpha: 0.92),
            dropShadow: NSColor(srgbRed: 0x12 / 255.0, green: 0x0B / 255.0, blue: 0x03 / 255.0, alpha: 0.42),
            headerText: NSColor(srgbRed: 0xFF / 255.0, green: 0xEB / 255.0, blue: 0xC2 / 255.0, alpha: 1.0),
            bodyText: NSColor(srgbRed: 0xFF / 255.0, green: 0xF4 / 255.0, blue: 0xDE / 255.0, alpha: 1.0),
            mutedTag: NSColor(srgbRed: 0xF7 / 255.0, green: 0xC6 / 255.0, blue: 0x6A / 255.0, alpha: 1.0),
            waitingTag: NSColor(srgbRed: 0xF7 / 255.0, green: 0xC6 / 255.0, blue: 0x6A / 255.0, alpha: 1.0),
            failedTag: NSColor(srgbRed: 0xF0 / 255.0, green: 0x7A / 255.0, blue: 0x82 / 255.0, alpha: 1.0),
            accentStripe: NSColor(srgbRed: 0xF5 / 255.0, green: 0xB0 / 255.0, blue: 0x41 / 255.0, alpha: 1.0)
        )

        static let interactionLight = BubblePalette(
            ink: NSColor(srgbRed: 0x4F / 255.0, green: 0x7B / 255.0, blue: 0x8F / 255.0, alpha: 1.0),
            bg: NSColor(srgbRed: 0xF4 / 255.0, green: 0xF9 / 255.0, blue: 0xFB / 255.0, alpha: 0.96),
            innerShadow: NSColor(srgbRed: 0xDC / 255.0, green: 0xE8 / 255.0, blue: 0xEE / 255.0, alpha: 0.92),
            innerHighlight: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.92),
            dropShadow: NSColor(srgbRed: 0x16 / 255.0, green: 0x26 / 255.0, blue: 0x30 / 255.0, alpha: 0.18),
            headerText: NSColor(srgbRed: 0x26 / 255.0, green: 0x42 / 255.0, blue: 0x50 / 255.0, alpha: 1.0),
            bodyText: NSColor(srgbRed: 0x23 / 255.0, green: 0x33 / 255.0, blue: 0x3D / 255.0, alpha: 1.0),
            mutedTag: NSColor(srgbRed: 0x3E / 255.0, green: 0x6E / 255.0, blue: 0x82 / 255.0, alpha: 1.0),
            waitingTag: NSColor(srgbRed: 0.68, green: 0.44, blue: 0.12, alpha: 1.0),
            failedTag: NSColor(srgbRed: 0.74, green: 0.22, blue: 0.26, alpha: 1.0),
            accentStripe: nil
        )

        static let interactionDark = BubblePalette(
            ink: NSColor(srgbRed: 0x5B / 255.0, green: 0x8D / 255.0, blue: 0xA3 / 255.0, alpha: 0.95),
            bg: NSColor(srgbRed: 0x23 / 255.0, green: 0x2E / 255.0, blue: 0x36 / 255.0, alpha: 0.93),
            innerShadow: NSColor(srgbRed: 0x19 / 255.0, green: 0x22 / 255.0, blue: 0x29 / 255.0, alpha: 0.92),
            innerHighlight: NSColor(srgbRed: 0x36 / 255.0, green: 0x49 / 255.0, blue: 0x57 / 255.0, alpha: 0.90),
            dropShadow: NSColor(srgbRed: 0x07 / 255.0, green: 0x0C / 255.0, blue: 0x10 / 255.0, alpha: 0.34),
            headerText: NSColor(srgbRed: 0xE2 / 255.0, green: 0xF0 / 255.0, blue: 0xF5 / 255.0, alpha: 1.0),
            bodyText: NSColor(srgbRed: 0xD6 / 255.0, green: 0xE5 / 255.0, blue: 0xEC / 255.0, alpha: 1.0),
            mutedTag: NSColor(srgbRed: 0x88 / 255.0, green: 0xBD / 255.0, blue: 0xD1 / 255.0, alpha: 1.0),
            waitingTag: NSColor(srgbRed: 0xEB / 255.0, green: 0xBA / 255.0, blue: 0x66 / 255.0, alpha: 1.0),
            failedTag: NSColor(srgbRed: 0xF0 / 255.0, green: 0x7A / 255.0, blue: 0x82 / 255.0, alpha: 1.0),
            accentStripe: nil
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

    private func resolveFlags(
        kind: BubbleKind,
        isAsking: Bool,
        isInteraction: Bool
    ) -> (asking: Bool, interaction: Bool) {
        let asking = isAsking || kind.rawValue == "asking"
        let interaction = !asking && (isInteraction || kind.rawValue == "interaction")
        return (asking, interaction)
    }

    func measureMetrics(
        bot: StageBotState,
        language: StageLanguage,
        isDark: Bool,
        isAsking: Bool = false,
        isInteraction: Bool = false,
        cwdBasename: String? = nil
    ) -> CachedMetrics? {
        guard let bubble = bot.bubble, bubble.alpha > 0.01, !bubble.text.isEmpty else {
            return nil
        }

        let safeText = BubbleTextSanitizer.sanitizeDisplayText(bubble.text)
        guard !safeText.isEmpty else { return nil }
        let safeHeader = BubbleTextSanitizer.sanitizeDisplayText(
            bot.displayName,
            maxLength: StageProtocol.maxDisplayNameLength,
            preserveNewlines: false
        )
        let safeBasename = BubbleTextSanitizer.sanitizeBasename(
            cwdBasename,
            maxLength: BubbleTextSanitizer.maxBubbleBasenameDisplayLength
        )

        let flags = resolveFlags(kind: bubble.kind, isAsking: isAsking, isInteraction: isInteraction)
        let key = CacheKey(
            text: safeText,
            kind: bubble.kind,
            displayName: safeHeader,
            cwdBasename: safeBasename,
            language: language,
            isDark: isDark,
            isAsking: flags.asking,
            isInteraction: flags.interaction
        )
        if let cached = metricsCache[key] {
            return cached
        }

        let statusTag: String? = {
            if flags.asking {
                return language == .zh ? "待答" : "Asking"
            }
            if flags.interaction {
                return language == .zh ? "协作" : "Collab"
            }
            switch bubble.kind.rawValue {
            case "tts": return language == .zh ? "语音" : "Voice"
            case "waiting": return language == .zh ? "等待" : "Waiting"
            case "failed": return language == .zh ? "异常" : "Error"
            default: return nil
            }
        }()

        let extraLeftPad: CGFloat = flags.asking ? 4.0 : 0.0
        let iconLeadWidth: CGFloat = flags.asking ? 18.0 : (flags.interaction ? 18.0 : 14.0)
        let maxTextWidth = maxBubbleWidth - horizontalPadding * 2 - px * 2 - extraLeftPad
        let lines = wrapText(safeText, maxWidth: maxTextWidth)
        let bodyLineHeight: CGFloat = 16.5
        let headerHeight: CGFloat = 15.0

        // Account for leading icon badge + header text + optional safe basename + " · <tag>" suffix
        var contentWidth: CGFloat = measureWidth(safeHeader, font: headerFont) + iconLeadWidth
        if let base = safeBasename {
            contentWidth += measureWidth("· \(base)", font: tagFont) + 6.0
        }
        if let tag = statusTag {
            contentWidth += measureWidth("· \(tag)", font: tagFont) + 8.0
        }
        for line in lines {
            contentWidth = max(contentWidth, measureWidth(line, font: bodyFont))
        }

        let rawWidth = contentWidth + horizontalPadding * 2 + px * 2 + extraLeftPad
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
        popInProgress: CGFloat = 1.0,
        isAsking: Bool = false,
        isInteraction: Bool = false,
        cwdBasename: String? = nil
    ) -> SingleBubbleLayout? {
        guard let bubble = bot.bubble, bubble.alpha > 0.01, !bubble.text.isEmpty,
              let metrics = measureMetrics(
                bot: bot,
                language: language,
                isDark: isDark,
                isAsking: isAsking,
                isInteraction: isInteraction,
                cwdBasename: cwdBasename
              ) else {
            return nil
        }

        let flags = resolveFlags(kind: bubble.kind, isAsking: isAsking, isInteraction: isInteraction)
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
            cwdBasename: cwdBasename,
            accentColor: accent,
            statusTag: metrics.statusTag,
            bubbleKind: bubble.kind,
            lines: metrics.lines,
            alpha: CGFloat(bubble.alpha),
            isDark: isDark,
            popInProgress: min(max(popInProgress, 0.0), 1.0),
            isAsking: flags.asking,
            isInteraction: flags.interaction
        )
    }

    func draw(_ layout: SingleBubbleLayout, in ctx: CGContext) {
        let pal: BubblePalette = {
            if layout.isAsking {
                return layout.isDark ? .askingDark : .askingLight
            }
            if layout.isInteraction {
                return layout.isDark ? .interactionDark : .interactionLight
            }
            return layout.isDark ? .dark : .light
        }()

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

        // Left warm amber reminder stripe for `.asking` bubbles
        if let stripe = pal.accentStripe {
            ctx.setFillColor(stripe.cgColor)
            ctx.fill(CGRect(x: r.minX + p, y: r.minY + p * 2, width: p, height: max(0.0, r.height - p * 4)))
        }

        drawPixelTail(in: ctx, bubbleRect: r, tipX: layout.tailTipX, direction: layout.tailDirection, palette: pal)

        let accentCG = CGColor(
            srgbRed: layout.accentColor.r,
            green: layout.accentColor.g,
            blue: layout.accentColor.b,
            alpha: 1.0
        )
        let extraLeftPad: CGFloat = layout.isAsking ? 4.0 : 0.0
        let contentStartX = r.minX + horizontalPadding + p + extraLeftPad
        let headerBaselineY = r.maxY - topPadding - p - 13.0
        let nameX: CGFloat

        if layout.isAsking {
            // Crisp 10x10 amber pixel `!` reminder badge
            let badgeRect = CGRect(
                x: snapToGrid(contentStartX),
                y: snapToGrid(headerBaselineY + 1.0),
                width: p * 5,
                height: p * 5
            )
            let badgeFill = layout.isDark
                ? CGColor(srgbRed: 0xF5 / 255.0, green: 0xB0 / 255.0, blue: 0x41 / 255.0, alpha: 1.0)
                : CGColor(srgbRed: 0xE8 / 255.0, green: 0x92 / 255.0, blue: 0x16 / 255.0, alpha: 1.0)
            let markColor = layout.isDark
                ? CGColor(srgbRed: 0x2B / 255.0, green: 0x1B / 255.0, blue: 0x05 / 255.0, alpha: 1.0)
                : CGColor(srgbRed: 1.0, green: 0.99, blue: 0.94, alpha: 1.0)
            ctx.setFillColor(pal.ink.cgColor)
            ctx.fill(badgeRect)
            ctx.setFillColor(badgeFill)
            ctx.fill(CGRect(x: badgeRect.minX, y: badgeRect.minY, width: badgeRect.width, height: badgeRect.height).insetBy(dx: 1.0, dy: 1.0))
            ctx.setFillColor(markColor)
            // `!` stem and dot snapped to half-pixel crispness
            ctx.fill(CGRect(x: badgeRect.minX + 4.0, y: badgeRect.minY + 4.0, width: 2.0, height: 4.0))
            ctx.fill(CGRect(x: badgeRect.minX + 4.0, y: badgeRect.minY + 1.5, width: 2.0, height: 1.5))
            nameX = badgeRect.maxX + 6.0
        } else if layout.isInteraction {
            // Two linked 4x4 pixel nodes in muted teal + bot accent to denote cross-bot interaction
            let leftNode = CGRect(
                x: snapToGrid(contentStartX),
                y: snapToGrid(headerBaselineY + 3.0),
                width: p * 2,
                height: p * 2
            )
            let rightNode = CGRect(
                x: leftNode.maxX + p,
                y: leftNode.minY,
                width: p * 2,
                height: p * 2
            )
            ctx.setFillColor(pal.ink.cgColor)
            ctx.fill(leftNode.insetBy(dx: -1.0, dy: -1.0))
            ctx.fill(rightNode.insetBy(dx: -1.0, dy: -1.0))
            ctx.fill(CGRect(x: leftNode.maxX, y: leftNode.midY - 0.5, width: p, height: 1.0))
            ctx.setFillColor(pal.mutedTag.cgColor)
            ctx.fill(leftNode)
            ctx.setFillColor(accentCG)
            ctx.fill(rightNode)
            nameX = rightNode.maxX + 6.0
        } else {
            let gemRect = CGRect(
                x: snapToGrid(contentStartX),
                y: snapToGrid(headerBaselineY + 3.0),
                width: p * 3,
                height: p * 3
            )
            ctx.setFillColor(pal.ink.cgColor)
            ctx.fill(gemRect.insetBy(dx: -1.0, dy: -1.0))
            ctx.setFillColor(accentCG)
            ctx.fill(gemRect)
            nameX = gemRect.maxX + 6.0
        }

        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let nameAttrs: [NSAttributedString.Key: Any] = [
            .font: headerFont,
            .foregroundColor: pal.headerText
        ]
        let namePoint = NSPoint(x: nameX, y: headerBaselineY)
        let maxHeaderW = max(24.0, r.maxX - horizontalPadding - p - namePoint.x)
        let headerReserveForSuffix: CGFloat = (layout.sanitizedBasename != nil || layout.statusTag != nil) ? 56.0 : 0.0
        let effectiveHeaderMaxW = max(24.0, min(maxHeaderW, max(24.0, maxHeaderW - headerReserveForSuffix)))
        let headerStr = truncateLine(layout.headerText, font: headerFont, maxWidth: effectiveHeaderMaxW)
        (headerStr as NSString).draw(at: namePoint, withAttributes: nameAttrs)

        var suffixX = namePoint.x + (headerStr as NSString).size(withAttributes: nameAttrs).width + 4.0

        if let base = layout.sanitizedBasename {
            let baseAttrs: [NSAttributedString.Key: Any] = [
                .font: tagFont,
                .foregroundColor: pal.mutedTag
            ]
            let reserveForTag: CGFloat = layout.statusTag != nil ? 38.0 : 0.0
            let remainingBaseW = r.maxX - horizontalPadding - p - suffixX - reserveForTag
            if remainingBaseW > 20.0 {
                let baseText = truncateLine("· \(base)", font: tagFont, maxWidth: remainingBaseW)
                (baseText as NSString).draw(
                    at: NSPoint(x: suffixX, y: headerBaselineY + 0.5),
                    withAttributes: baseAttrs
                )
                suffixX += (baseText as NSString).size(withAttributes: baseAttrs).width + 4.0
            }
        }

        if let tag = layout.statusTag {
            let tagColor: NSColor = {
                if layout.isAsking || layout.isInteraction {
                    return pal.mutedTag
                }
                switch layout.bubbleKind.rawValue {
                case "failed": return pal.failedTag
                case "waiting": return pal.waitingTag
                default: return pal.mutedTag
                }
            }()
            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: tagFont,
                .foregroundColor: tagColor
            ]
            let remainingTagW = r.maxX - horizontalPadding - p - suffixX
            if remainingTagW > 18.0 {
                let tagText = truncateLine("· \(tag)", font: tagFont, maxWidth: remainingTagW)
                (tagText as NSString).draw(
                    at: NSPoint(x: suffixX, y: headerBaselineY + 0.5),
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
                at: NSPoint(x: contentStartX, y: y),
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
