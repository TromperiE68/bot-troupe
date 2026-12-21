import CoreGraphics
import Foundation
import OrcaPetStageCore

/// 16-bit pixel activity badge kinds matching `BotActivityKind` raw values.
public enum ActivityBadgeKind: String, CaseIterable, Sendable {
    case thinking
    case reading
    case coding
    case running
    case running_cmd
    case searching
    case compacting
    case asking
    case proud

    public var frameCount: Int {
        switch self {
        case .running_cmd:
            return 2
        case .thinking, .reading, .coding, .running, .searching, .compacting, .asking, .proud:
            return 3
        }
    }
}

/// Pure CoreGraphics 16-bit pixel activity badge renderer.
/// Uses nearest-neighbor pixel blocks with zero external image assets and a thread-safe in-memory cache.
public final class ActivityBadgeRenderer {
    public static let logicalSize: Int = 14
    public static let pixelScale: Int = 3
    public static let imageSize: Int = logicalSize * pixelScale // 42x42 px

    private struct CacheKey: Hashable {
        let kind: ActivityBadgeKind
        let frame: Int
        let darkMode: Bool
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

    private struct PlateColors {
        let border: RGB
        let bg: RGB
        let highlight: RGB
        let shadow: RGB
    }

    private struct PixelCanvas {
        let ctx: CGContext

        func px(_ x: Int, _ y: Int, _ color: RGB, alpha: CGFloat = 1.0) {
            guard x >= 0, x < ActivityBadgeRenderer.logicalSize,
                  y >= 0, y < ActivityBadgeRenderer.logicalSize else { return }
            ctx.setFillColor(color.cgColor(alpha: alpha))
            ctx.fill(CGRect(
                x: x * ActivityBadgeRenderer.pixelScale,
                y: y * ActivityBadgeRenderer.pixelScale,
                width: ActivityBadgeRenderer.pixelScale,
                height: ActivityBadgeRenderer.pixelScale
            ))
        }

        func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: RGB, alpha: CGFloat = 1.0) {
            guard w > 0, h > 0 else { return }
            for dy in 0..<h {
                for dx in 0..<w {
                    px(x + dx, y + dy, color, alpha: alpha)
                }
            }
        }
    }

    private struct SessionCountCacheKey: Hashable {
        let label: String
        let hasAsking: Bool
        let darkMode: Bool
    }

    private static let lock = NSLock()
    private static var cache: [CacheKey: CGImage] = [:]
    private static var sessionCountCache: [SessionCountCacheKey: CGImage] = [:]
    private static let maxSessionCountCacheEntries: Int = 128

    public static func clearCache() {
        lock.lock()
        cache.removeAll(keepingCapacity: false)
        sessionCountCache.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    public static func shouldShowSessionCountBadge(count: Int) -> Bool {
        SessionBadgeSpec.shouldShow(count: count)
    }

    public static func sessionBadgeLabel(count: Int) -> String? {
        SessionBadgeSpec.label(for: count)
    }

    /// Renders a minimal crisp pixel `×N` concurrent-session badge strictly when `count >= 2`.
    /// Returns `nil` for `count < 2`. Amber styling highlights when any active session is `asking`.
    public static func renderSessionCountBadge(
        count: Int,
        hasAsking: Bool = false,
        darkMode: Bool
    ) -> CGImage? {
        guard let spec = SessionBadgeSpec.from(count: count, hasAsking: hasAsking) else {
            return nil
        }
        let key = SessionCountCacheKey(label: spec.label, hasAsking: spec.isAmber, darkMode: darkMode)

        lock.lock()
        if let cached = sessionCountCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let image = makeSessionCountBadgeImage(label: spec.label, hasAsking: spec.isAmber, darkMode: darkMode) else {
            return nil
        }

        lock.lock()
        if sessionCountCache.count >= maxSessionCountCacheEntries {
            sessionCountCache.removeAll(keepingCapacity: true)
        }
        sessionCountCache[key] = image
        lock.unlock()
        return image
    }

    /// Snapshot convenience overload: reads `badgeCount` (`asking` + `working` only) and `urgency == .asking`.
    public static func renderSessionCountBadge(for snapshot: HarnessSnapshot, darkMode: Bool) -> CGImage? {
        guard let spec = SessionBadgeSpec.from(snapshot: snapshot) else { return nil }
        return renderSessionCountBadge(count: spec.count, hasAsking: spec.isAmber, darkMode: darkMode)
    }

    /// Snapshot convenience overload for split Orca named Bots.
    public static func renderSessionCountBadge(for snapshot: NamedBotSnapshot, darkMode: Bool) -> CGImage? {
        guard let spec = SessionBadgeSpec.from(snapshot: snapshot) else { return nil }
        return renderSessionCountBadge(count: spec.count, hasAsking: spec.isAmber, darkMode: darkMode)
    }

    public static func renderBadge(
        kind: ActivityBadgeKind,
        frameIndex: Int,
        darkMode: Bool
    ) -> CGImage? {
        let count = kind.frameCount
        let frame = ((frameIndex % count) + count) % count
        let key = CacheKey(kind: kind, frame: frame, darkMode: darkMode)

        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let image = makeBadgeImage(kind: kind, frame: frame, darkMode: darkMode) else {
            return nil
        }

        lock.lock()
        cache[key] = image
        lock.unlock()
        return image
    }

    private static func plateColors(for kind: ActivityBadgeKind, darkMode: Bool) -> PlateColors {
        switch kind {
        case .asking:
            return darkMode
                ? PlateColors(border: RGB(0xF6B442), bg: RGB(0x4A310E), highlight: RGB(0x734E18), shadow: RGB(0x311F07))
                : PlateColors(border: RGB(0xC26D06), bg: RGB(0xFFF1C2), highlight: RGB(0xFFFBEA), shadow: RGB(0xE8C872))
        case .proud:
            return darkMode
                ? PlateColors(border: RGB(0xF6C945), bg: RGB(0x352547), highlight: RGB(0x523B6B), shadow: RGB(0x21152E))
                : PlateColors(border: RGB(0xC98808), bg: RGB(0xFFF8DF), highlight: RGB(0xFFFFFF), shadow: RGB(0xE8D296))
        case .running:
            return darkMode
                ? PlateColors(border: RGB(0xE8B24A), bg: RGB(0x2B2418), highlight: RGB(0x4A3C24), shadow: RGB(0x1C170F))
                : PlateColors(border: RGB(0x8C5618), bg: RGB(0xFFF6E0), highlight: RGB(0xFFFFFF), shadow: RGB(0xE8D2A4))
        case .running_cmd:
            return darkMode
                ? PlateColors(border: RGB(0x587D6F), bg: RGB(0x16201D), highlight: RGB(0x2A3D36), shadow: RGB(0x0D1412))
                : PlateColors(border: RGB(0x222D2A), bg: RGB(0x18221F), highlight: RGB(0x2F423C), shadow: RGB(0x0F1715))
        case .coding:
            return darkMode
                ? PlateColors(border: RGB(0x6176AD), bg: RGB(0x1F2438), highlight: RGB(0x343D5E), shadow: RGB(0x141826))
                : PlateColors(border: RGB(0x2F3B5C), bg: RGB(0xF2F5FC), highlight: RGB(0xFFFFFF), shadow: RGB(0xCFD8EB))
        case .reading:
            return darkMode
                ? PlateColors(border: RGB(0x7D7399), bg: RGB(0x2D283B), highlight: RGB(0x463E5C), shadow: RGB(0x1F1B2B))
                : PlateColors(border: RGB(0x362E47), bg: RGB(0xFFFBF2), highlight: RGB(0xFFFFFF), shadow: RGB(0xE3D8C3))
        case .searching:
            return darkMode
                ? PlateColors(border: RGB(0x5893A8), bg: RGB(0x1F2F38), highlight: RGB(0x324B59), shadow: RGB(0x142026))
                : PlateColors(border: RGB(0x2B5769), bg: RGB(0xF0FAFD), highlight: RGB(0xFFFFFF), shadow: RGB(0xCBE3EC))
        case .compacting:
            return darkMode
                ? PlateColors(border: RGB(0x8E79A8), bg: RGB(0x2C2538), highlight: RGB(0x463B59), shadow: RGB(0x1D1826))
                : PlateColors(border: RGB(0x433559), bg: RGB(0xF8F4FC), highlight: RGB(0xFFFFFF), shadow: RGB(0xDDD3E8))
        case .thinking:
            return darkMode
                ? PlateColors(border: RGB(0x6D638F), bg: RGB(0x2B273A), highlight: RGB(0x443E5C), shadow: RGB(0x1E1B29))
                : PlateColors(border: RGB(0x2D273E), bg: RGB(0xFFFDF5), highlight: RGB(0xFFFFFF), shadow: RGB(0xE5DCC8))
        }
    }

    private static func makeBadgeImage(
        kind: ActivityBadgeKind,
        frame: Int,
        darkMode: Bool
    ) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: imageSize,
            height: imageSize,
            bitsPerComponent: 8,
            bytesPerRow: imageSize * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: imageSize, height: imageSize))
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)

        let canvas = PixelCanvas(ctx: ctx)
        let plate = plateColors(for: kind, darkMode: darkMode)

        // Rounded 14x14 stepped pixel plate with inner bevel highlight/shadow
        canvas.rect(2, 0, 10, 1, plate.border)
        canvas.rect(2, 13, 10, 1, plate.border)
        canvas.px(1, 1, plate.border)
        canvas.px(12, 1, plate.border)
        canvas.px(1, 12, plate.border)
        canvas.px(12, 12, plate.border)
        canvas.rect(0, 2, 1, 10, plate.border)
        canvas.rect(13, 2, 1, 10, plate.border)

        canvas.rect(2, 1, 10, 12, plate.bg)
        canvas.rect(1, 2, 12, 10, plate.bg)

        canvas.rect(2, 12, 10, 1, plate.highlight)
        canvas.rect(2, 1, 10, 1, plate.shadow)

        switch kind {
        case .thinking:
            drawThinking(frame: frame, darkMode: darkMode, on: canvas)
        case .reading:
            drawReading(frame: frame, darkMode: darkMode, on: canvas)
        case .coding:
            drawCoding(frame: frame, darkMode: darkMode, on: canvas)
        case .running:
            drawRunning(frame: frame, darkMode: darkMode, on: canvas)
        case .running_cmd:
            drawRunningCmd(frame: frame, on: canvas)
        case .searching:
            drawSearching(frame: frame, darkMode: darkMode, on: canvas)
        case .compacting:
            drawCompacting(frame: frame, darkMode: darkMode, on: canvas)
        case .asking:
            drawAsking(frame: frame, darkMode: darkMode, on: canvas)
        case .proud:
            drawProud(frame: frame, darkMode: darkMode, on: canvas)
        }

        return ctx.makeImage()
    }

    private static func drawThinking(frame: Int, darkMode: Bool, on c: PixelCanvas) {
        let dimDot = darkMode ? RGB(0x8E85AD) : RGB(0x8C82A1)
        let activeDot = darkMode ? RGB(0x5CE1E6) : RGB(0x168CA8)
        let activeTop = darkMode ? RGB(0xC6F8FA) : RGB(0x73D7EB)
        let cloudAccent = darkMode ? RGB(0x3F3957) : RGB(0xEFE8D8)

        // Subtle miniature thought-bubble tail in bottom-left
        c.px(2, 2, cloudAccent, alpha: 0.95)
        c.rect(3, 3, 2, 1, cloudAccent, alpha: 0.85)

        let xs = [3, 6, 9]
        for (idx, x) in xs.enumerated() {
            let isActive = idx == frame
            let y = isActive ? 7 : 6
            c.rect(x, y, 2, 2, isActive ? activeDot : dimDot)
            if isActive {
                c.px(x, y + 1, activeTop)
                c.rect(x, 5, 2, 1, dimDot, alpha: 0.25)
            }
        }
    }

    private static func drawReading(frame: Int, darkMode: Bool, on c: PixelCanvas) {
        let cover = darkMode ? RGB(0x5A99B5) : RGB(0x2E5D78)
        let spine = darkMode ? RGB(0x233847) : RGB(0x1F3E52)
        let page = darkMode ? RGB(0xFAF4E6) : RGB(0xFFFFFF)
        let pageTopEdge = darkMode ? RGB(0xC9BEA8) : RGB(0x9FB1BD)
        let pageShade = darkMode ? RGB(0xD9CFBA) : RGB(0xDCE3E8)
        let line = darkMode ? RGB(0x827A94) : RGB(0x706985)
        let glint = darkMode ? RGB(0xF6C945) : RGB(0xD98B0A)

        // Outer book cover + base shadow
        c.rect(2, 3, 10, 1, cover)
        c.rect(2, 4, 1, 5, cover)
        c.rect(11, 4, 1, 5, cover)
        c.rect(6, 3, 2, 6, spine)

        // Left & right crisp pages with top edge definition
        c.rect(3, 4, 3, 5, page)
        c.rect(8, 4, 3, 5, page)
        c.rect(3, 8, 3, 1, pageTopEdge)
        c.rect(8, 8, 3, 1, pageTopEdge)
        c.rect(3, 4, 3, 1, pageShade)
        c.rect(8, 4, 3, 1, pageShade)

        // Text lines
        c.rect(3, 7, 2, 1, line, alpha: 0.9)
        c.rect(3, 5, 3, 1, line, alpha: 0.6)
        c.rect(9, 7, 2, 1, line, alpha: 0.9)
        c.rect(8, 5, 2, 1, line, alpha: 0.6)

        // Turning page animation across 3 frames
        switch frame {
        case 0:
            c.rect(6, 9, 2, 1, spine, alpha: 0.95)
            c.px(9, 10, glint, alpha: 0.8)
        case 1:
            c.rect(7, 9, 2, 1, page)
            c.px(8, 10, pageTopEdge)
            c.px(9, 9, pageTopEdge)
            c.px(7, 9, pageShade)
        default:
            c.rect(4, 9, 3, 1, page)
            c.px(5, 10, pageTopEdge)
            c.px(4, 9, pageTopEdge)
            c.px(10, 10, glint)
        }
    }

    private static func drawCoding(frame: Int, darkMode: Bool, on c: PixelCanvas) {
        let bracket = darkMode ? RGB(0x5CE1E6) : RGB(0x0D7A96)
        let slashBright = darkMode ? RGB(0xF6C945) : RGB(0xC97D0C)
        let slashDim = darkMode ? RGB(0x8C783B) : RGB(0xC29A55)
        let spark = darkMode ? RGB(0xFFFFFF) : RGB(0x28A79E)

        // `<`
        c.px(3, 9, bracket)
        c.px(2, 8, bracket)
        c.px(1, 7, bracket)
        c.px(2, 6, bracket)
        c.px(3, 5, bracket)

        // `>`
        c.px(10, 9, bracket)
        c.px(11, 8, bracket)
        c.px(12, 7, bracket)
        c.px(11, 6, bracket)
        c.px(10, 5, bracket)

        // `/`
        let slash = (frame == 1) ? slashDim : slashBright
        c.px(8, 10, slash)
        c.px(7, 9, slash)
        c.px(7, 8, slash)
        c.px(6, 7, slash)
        c.px(6, 6, slash)
        c.px(5, 5, slash)
        c.px(5, 4, slash)

        if frame == 2 {
            c.px(11, 10, spark)
            c.px(2, 3, slashBright, alpha: 0.9)
        } else if frame == 0 {
            c.px(6, 7, spark, alpha: 0.85)
        }
    }

    private static func drawRunning(frame: Int, darkMode: Bool, on c: PixelCanvas) {
        let rim = darkMode ? RGB(0xF6C945) : RGB(0xB86F14)
        let body = darkMode ? RGB(0xD99626) : RGB(0xE6A12E)
        let hi = darkMode ? RGB(0xFFF3B0) : RGB(0xFFE88A)
        let hub = darkMode ? RGB(0x5CE1E6) : RGB(0x168CA8)
        let hole = darkMode ? RGB(0x2B2418) : RGB(0xFFF6E0)

        // Core octagonal gear body centered at (6..7, 6..7)
        c.rect(5, 4, 4, 6, rim)
        c.rect(4, 5, 6, 4, rim)
        c.rect(5, 5, 4, 4, body)
        c.rect(6, 6, 2, 2, hole)

        // Rotating 3-frame gear teeth clearly distinct from `.running_cmd`'s terminal `>_`
        switch frame {
        case 0:
            c.rect(6, 10, 2, 2, rim)
            c.rect(6, 2, 2, 2, rim)
            c.rect(2, 6, 2, 2, rim)
            c.rect(10, 6, 2, 2, rim)
            c.px(6, 11, hi)
            c.px(6, 7, hub)
            c.px(7, 6, hi)
        case 1:
            c.px(7, 10, rim); c.px(8, 10, rim)
            c.px(5, 3, rim); c.px(6, 3, rim)
            c.px(3, 7, rim); c.px(3, 8, rim)
            c.px(10, 5, rim); c.px(10, 6, rim)
            c.px(10, 9, hi)
            c.px(7, 7, hub)
            c.px(6, 6, hi)
        default:
            c.rect(9, 9, 2, 2, rim)
            c.rect(3, 9, 2, 2, rim)
            c.rect(9, 3, 2, 2, rim)
            c.rect(3, 3, 2, 2, rim)
            c.px(10, 10, hi)
            c.px(6, 6, hub)
            c.px(7, 7, hi)
        }
    }

    private static func drawRunningCmd(frame: Int, on c: PixelCanvas) {
        let topBar = RGB(0x283833)
        let ledA = RGB(0xE8826E)
        let ledB = frame == 0 ? RGB(0x57D68C) : RGB(0xF6C945)
        let prompt = RGB(0x4CF28A)
        let cursorOn = RGB(0x89FFB3)
        let cursorDim = RGB(0x224D34)

        // Minimal retro terminal header strip
        c.rect(2, 10, 10, 1, topBar)
        c.px(2, 11, ledA, alpha: 0.95)
        c.px(4, 11, ledB, alpha: 0.95)

        // Crisp `>` chevron
        c.px(3, 8, prompt)
        c.px(4, 7, prompt)
        c.px(5, 6, prompt)
        c.px(4, 5, prompt)
        c.px(3, 4, prompt)

        // Blinking `_` cursor
        c.rect(7, 4, 4, 1, frame == 0 ? cursorOn : cursorDim)
        if frame == 0 {
            c.px(10, 5, prompt, alpha: 0.45)
        }
    }

    private static func drawSearching(frame: Int, darkMode: Bool, on c: PixelCanvas) {
        let rim = darkMode ? RGB(0xA4D4E6) : RGB(0x234A5E)
        let glass = darkMode ? RGB(0x2E627A) : RGB(0xB8E9F7)
        let glint = RGB(0xFFFFFF)
        let handle = darkMode ? RGB(0xE0A96D) : RGB(0x7D5432)
        let handleDark = darkMode ? RGB(0x8A5D33) : RGB(0x4A301A)
        let radar = darkMode ? RGB(0x5CE1E6) : RGB(0x0E93B0)

        // Lens glass fill
        c.rect(4, 6, 3, 5, glass)
        c.rect(3, 7, 5, 3, glass)

        // Circular pixel rim centered at (5, 8)
        c.rect(4, 11, 3, 1, rim)
        c.px(3, 10, rim)
        c.px(7, 10, rim)
        c.rect(2, 7, 1, 3, rim)
        c.rect(8, 7, 1, 3, rim)
        c.px(3, 6, rim)
        c.px(7, 6, rim)
        c.rect(4, 5, 3, 1, rim)

        // Diagonal magnifying glass handle
        c.px(7, 5, handleDark)
        c.px(8, 5, handle)
        c.px(8, 4, handleDark)
        c.px(9, 4, handle)
        c.px(9, 3, handleDark)
        c.px(10, 3, handle)
        c.px(10, 2, handleDark)

        // Radar glint pulse
        switch frame {
        case 0:
            c.px(4, 9, glint, alpha: 0.95)
            c.px(5, 9, glint, alpha: 0.85)
            c.px(4, 8, glint, alpha: 0.80)
        case 1:
            c.px(5, 9, glint, alpha: 0.95)
            c.px(6, 8, glint, alpha: 0.85)
            c.px(5, 7, glint, alpha: 0.75)
            c.px(10, 10, radar)
        default:
            c.px(4, 9, glint, alpha: 0.9)
            c.px(9, 11, radar, alpha: 0.95)
            c.px(11, 10, radar, alpha: 0.95)
            c.px(11, 8, radar, alpha: 0.85)
        }
    }

    private static func drawCompacting(frame: Int, darkMode: Bool, on c: PixelCanvas) {
        let boxFill = darkMode ? RGB(0xB89167) : RGB(0xCFA06C)
        let boxShade = darkMode ? RGB(0x7D5D3D) : RGB(0x9E7142)
        let boxEdge = darkMode ? RGB(0x422F1C) : RGB(0x4F351C)
        let arrow = darkMode ? RGB(0xB39BFF) : RGB(0x6D45C7)
        let tape = darkMode ? RGB(0xF6E2A8) : RGB(0xFFF3C4)
        let ok = darkMode ? RGB(0x67E395) : RGB(0x28A860)

        switch frame {
        case 0:
            // Open box at bottom + high downward arrow
            c.rect(3, 2, 8, 4, boxEdge)
            c.rect(4, 3, 6, 2, boxFill)
            c.rect(4, 3, 6, 1, boxShade)
            c.px(2, 6, boxEdge)
            c.px(3, 5, boxFill)
            c.px(11, 6, boxEdge)
            c.px(10, 5, boxFill)

            c.rect(6, 9, 2, 3, arrow)
            c.rect(5, 8, 4, 1, arrow)
            c.rect(6, 7, 2, 1, arrow)
        case 1:
            // Box slightly squashed wide as arrow presses down
            c.rect(2, 2, 10, 3, boxEdge)
            c.rect(3, 3, 8, 1, boxFill)
            c.rect(3, 5, 8, 1, boxShade)

            c.rect(6, 7, 2, 3, arrow)
            c.rect(5, 6, 4, 1, arrow)
            c.rect(6, 5, 2, 1, arrow)
        default:
            // Neatly sealed box + confirmation gleam
            c.rect(3, 2, 8, 5, boxEdge)
            c.rect(4, 3, 6, 3, boxFill)
            c.rect(4, 3, 6, 1, boxShade)
            c.rect(6, 4, 2, 3, tape)

            c.px(5, 9, ok)
            c.px(6, 8, ok)
            c.px(7, 9, ok)
            c.px(8, 10, ok)
        }
    }

    private static func drawAsking(frame: Int, darkMode: Bool, on c: PixelCanvas) {
        let ink = darkMode ? RGB(0xFFF3C4) : RGB(0x5A2F02)
        let spark = darkMode ? RGB(0xFFE066) : RGB(0xE88200)

        if frame == 2 {
            // Bold exclamation reminder flash `!`
            c.rect(6, 6, 2, 5, ink)
            c.rect(6, 3, 2, 2, ink)
            c.px(2, 10, spark)
            c.px(11, 10, spark)
            c.px(2, 3, spark, alpha: 0.9)
            c.px(11, 3, spark, alpha: 0.9)
        } else {
            let dy = (frame == 1) ? 1 : 0
            // Bold `?`
            c.rect(5, 9 + dy, 4, 1, ink)
            c.rect(4, 8 + dy, 2, 1, ink)
            c.rect(8, 8 + dy, 2, 1, ink)
            c.rect(8, 7 + dy, 2, 1, ink)
            c.rect(7, 6 + dy, 2, 1, ink)
            c.rect(6, 5 + dy, 2, 1, ink)
            c.rect(6, 3 + dy, 2, 1, ink)
            if frame == 1 {
                c.px(2, 10, spark)
                c.px(11, 10, spark)
            }
        }
    }

    private static func drawProud(frame: Int, darkMode: Bool, on c: PixelCanvas) {
        let gold = darkMode ? RGB(0xF6C945) : RGB(0xE39B0B)
        let goldLight = darkMode ? RGB(0xFFF3A8) : RGB(0xFFE566)
        let goldShade = darkMode ? RGB(0xB87A0B) : RGB(0x9E6404)
        let ruby = RGB(0xE8536B)
        let gemCyan = darkMode ? RGB(0x5CE1E6) : RGB(0x169AB8)
        let spark = darkMode ? RGB(0xFFFFFF) : RGB(0xD98A00)

        // Crown base band
        c.rect(3, 3, 8, 1, goldShade)
        c.rect(3, 4, 8, 1, gold)

        // Body wall
        c.rect(2, 5, 10, 2, gold)
        c.rect(2, 5, 1, 2, goldShade)
        c.rect(11, 5, 1, 2, goldShade)

        // Three symmetric peaks
        c.rect(2, 7, 2, 1, gold)
        c.px(2, 8, frame == 2 ? spark : goldLight)

        c.rect(6, 7, 2, 2, gold)
        c.rect(6, 9, 2, 1, frame == 1 ? spark : goldLight)

        c.rect(10, 7, 2, 1, gold)
        c.px(11, 8, frame == 2 ? spark : goldLight)

        // Band jewels
        c.px(4, 5, ruby)
        c.rect(6, 5, 2, 1, gemCyan)
        c.px(9, 5, ruby)

        // Sweeping crown highlight + non-overlapping cross sparkles
        if frame == 0 {
            c.px(3, 6, goldLight, alpha: 0.9)
            drawMiniCrossSpark(cx: 10, cy: 10, color: spark, on: c)
        } else if frame == 1 {
            c.rect(6, 6, 2, 2, goldLight, alpha: 0.95)
            drawMiniCrossSpark(cx: 3, cy: 10, color: spark, on: c)
            c.px(10, 10, goldLight, alpha: 0.9)
        } else {
            drawMiniCrossSpark(cx: 3, cy: 10, color: spark, on: c)
            drawMiniCrossSpark(cx: 10, cy: 10, color: spark, on: c)
        }
    }

    private static func drawMiniCrossSpark(cx: Int, cy: Int, color: RGB, on c: PixelCanvas) {
        c.px(cx, cy, color)
        c.px(cx - 1, cy, color, alpha: 0.65)
        c.px(cx + 1, cy, color, alpha: 0.65)
        c.px(cx, cy - 1, color, alpha: 0.65)
        c.px(cx, cy + 1, color, alpha: 0.65)
    }

    // MARK: - Concurrent Session `×N` Pixel Badge

    // 3x5 bitmap glyphs rendered top-to-bottom (`1` = ink pixel).
    private static func glyphRows(for ch: Character) -> [String] {
        switch ch {
        case "×", "x", "X":
            return ["000", "101", "010", "101", "000"]
        case "0":
            return ["111", "101", "101", "101", "111"]
        case "1":
            return ["010", "110", "010", "010", "111"]
        case "2":
            return ["111", "001", "111", "100", "111"]
        case "3":
            return ["111", "001", "111", "001", "111"]
        case "4":
            return ["101", "101", "111", "001", "001"]
        case "5":
            return ["111", "100", "111", "001", "111"]
        case "6":
            return ["111", "100", "111", "101", "111"]
        case "7":
            return ["111", "001", "001", "010", "010"]
        case "8":
            return ["111", "101", "111", "101", "111"]
        case "9":
            return ["111", "101", "111", "001", "111"]
        case "+":
            return ["000", "010", "111", "010", "000"]
        default:
            return ["000", "000", "000", "000", "000"]
        }
    }

    private static func makeSessionCountBadgeImage(
        label: String,
        hasAsking: Bool,
        darkMode: Bool
    ) -> CGImage? {
        let glyphs = label.map { glyphRows(for: $0) }
        guard !glyphs.isEmpty else { return nil }

        let glyphW = 3
        let glyphH = 5
        let spacing = 1
        let contentW = glyphs.count * glyphW + (glyphs.count - 1) * spacing
        let logicalW = contentW + 4 // 1px border + 1px padding each side
        let logicalH = glyphH + 4   // 1px border + 1px padding top/bottom
        let scale = pixelScale
        let widthPx = logicalW * scale
        let heightPx = logicalH * scale

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: widthPx * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: widthPx, height: heightPx))
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)

        let border: RGB
        let bg: RGB
        let highlight: RGB
        let shadow: RGB
        let ink: RGB

        if hasAsking {
            if darkMode {
                border = RGB(0xF6B442)
                bg = RGB(0x4A310E)
                highlight = RGB(0x734E18)
                shadow = RGB(0x311F07)
                ink = RGB(0xFFF3C4)
            } else {
                border = RGB(0xC26D06)
                bg = RGB(0xFFF1C2)
                highlight = RGB(0xFFFBEA)
                shadow = RGB(0xE8C872)
                ink = RGB(0x4A2B05)
            }
        } else {
            if darkMode {
                border = RGB(0x6D638F)
                bg = RGB(0x2B273A)
                highlight = RGB(0x443E5C)
                shadow = RGB(0x1E1B29)
                ink = RGB(0xF2ECDF)
            } else {
                border = RGB(0x2D273E)
                bg = RGB(0xFFFDF5)
                highlight = RGB(0xFFFFFF)
                shadow = RGB(0xE5DCC8)
                ink = RGB(0x262135)
            }
        }

        func fillLogical(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: RGB) {
            ctx.setFillColor(color.cgColor())
            ctx.fill(CGRect(x: x * scale, y: y * scale, width: w * scale, height: h * scale))
        }

        // Stepped rounded pixel pill (cuts 1 logical pixel from each corner).
        fillLogical(1, 0, logicalW - 2, 1, border)
        fillLogical(1, logicalH - 1, logicalW - 2, 1, border)
        fillLogical(0, 1, 1, logicalH - 2, border)
        fillLogical(logicalW - 1, 1, 1, logicalH - 2, border)

        fillLogical(1, 1, logicalW - 2, logicalH - 2, bg)
        fillLogical(1, logicalH - 2, logicalW - 2, 1, highlight)
        fillLogical(1, 1, logicalW - 2, 1, shadow)

        var cursorX = 2
        let topY = logicalH - 3
        for rows in glyphs {
            for (rowIdx, rowBits) in rows.enumerated() {
                let y = topY - rowIdx
                for (colIdx, bit) in rowBits.enumerated() where bit == "1" {
                    fillLogical(cursorX + colIdx, y, 1, 1, ink)
                }
            }
            cursorX += glyphW + spacing
        }

        return ctx.makeImage()
    }
}
