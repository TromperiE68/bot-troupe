import CoreGraphics
import Foundation

/// Pure CoreGraphics procedural 16-bit pixel companion generator.
/// Guarantees zero-asset out-of-the-box rendering across all 9 animations using each bot's signature color.
public enum ProceduralPetGenerator {
    public static let gridWidth: Int = 24
    public static let gridHeight: Int = 26
    public static let pixelScale: Int = 4
    public static let frameWidth: Int = gridWidth * pixelScale   // 96 px
    public static let frameHeight: Int = gridHeight * pixelScale // 104 px

    public static func generatePack(for profile: BotProfile) -> LoadedPetPack {
        let baseColor = profile.accentColor
        var framesByAnimation: [PetAnimationName: [CGImage]] = [:]
        var durationsByAnimation: [PetAnimationName: [Double]] = [:]
        var animationSpecs: [String: PetAnimationSpec] = [:]

        for anim in PetAnimationName.allCases {
            let durations = StageStateMachine.defaultDurations(for: anim)
            var frames: [CGImage] = []
            frames.reserveCapacity(durations.count)
            for idx in 0..<durations.count {
                if let img = renderFrame(animation: anim, frameIndex: idx, accent: baseColor) {
                    frames.append(img)
                }
            }
            framesByAnimation[anim] = frames
            durationsByAnimation[anim] = durations
            animationSpecs[anim.rawValue] = PetAnimationSpec(
                row: anim.expectedRow,
                frames: frames.count,
                frameDurationsMs: durations.map { Int(($0 * 1000.0).rounded()) }
            )
        }

        let fallbackSheet = framesByAnimation[.idle]?.first ?? makeEmptyImage()
        let manifest = PetManifest(
            id: "procedural-\(profile.id)",
            displayName: "\(profile.displayName) (Built-in Pixel)",
            description: "Built-in procedural 16-bit pixel companion",
            spritesheetPath: "procedural",
            frame: PetFrameSize(width: frameWidth, height: frameHeight),
            fps: 8.0,
            defaultAnimation: "idle",
            animations: animationSpecs
        )

        return LoadedPetPack(
            id: manifest.id,
            directoryName: "procedural",
            bundlePath: "",
            isProcedural: true,
            manifest: manifest,
            sheet: fallbackSheet,
            framesByAnimation: framesByAnimation,
            durationsByAnimation: durationsByAnimation
        )
    }

    private struct PixelPalette {
        let outline = BotRGB(hex: 0x231E30)
        let body: BotRGB
        let bodyLight: BotRGB
        let bodyShadow: BotRGB
        let face = BotRGB(hex: 0xFFFDF5)
        let faceShade = BotRGB(hex: 0xEAE3D2)
        let cheek = BotRGB(hex: 0xF299A8)
        let eye = BotRGB(hex: 0x231E30)
        let eyeShine = BotRGB(hex: 0xFFFFFF)
        let sparkGold = BotRGB(hex: 0xF6C945)
        let sparkCyan = BotRGB(hex: 0x5CE1E6)
        let alertRed = BotRGB(hex: 0xE55353)
        let okGreen = BotRGB(hex: 0x54C77B)

        init(accent: BotRGB) {
            self.body = accent
            self.bodyLight = accent.mixed(with: BotRGB(hex: 0xFFFFFF), factor: 0.38)
            self.bodyShadow = accent.mixed(with: BotRGB(hex: 0x1E182B), factor: 0.30)
        }
    }

    private static func renderFrame(animation: PetAnimationName, frameIndex: Int, accent: BotRGB) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: frameWidth,
            height: frameHeight,
            bitsPerComponent: 8,
            bytesPerRow: frameWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: frameWidth, height: frameHeight))
        ctx.interpolationQuality = .none
        ctx.setShouldAntialias(false)

        let pal = PixelPalette(accent: accent)

        func px(_ x: Int, _ yFromBottom: Int, _ color: BotRGB, alpha: Double = 1.0) {
            guard x >= 0, x < gridWidth, yFromBottom >= 0, yFromBottom < gridHeight else { return }
            ctx.setFillColor(CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: alpha))
            ctx.fill(CGRect(
                x: x * pixelScale,
                y: yFromBottom * pixelScale,
                width: pixelScale,
                height: pixelScale
            ))
        }

        func fillRect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: BotRGB, alpha: Double = 1.0) {
            for dy in 0..<h {
                for dx in 0..<w {
                    px(x + dx, y + dy, color, alpha: alpha)
                }
            }
        }

        // Compute pose parameters per animation frame
        var bobY = 0
        var shiftX = 0
        var facingDir = 0 // -1 left, 0 center, +1 right
        var blink = false
        var happyEyes = false
        var dizzyEyes = false
        var stepPhase = 0 // -1, 0, +1
        var waveArmUp = false

        switch animation {
        case .idle:
            bobY = (frameIndex == 1 || frameIndex == 2) ? 1 : 0
            blink = (frameIndex == 3)
        case .runningRight:
            facingDir = 1
            bobY = (frameIndex % 2 == 1) ? 1 : 0
            stepPhase = (frameIndex % 4 < 2) ? 1 : -1
        case .runningLeft:
            facingDir = -1
            bobY = (frameIndex % 2 == 1) ? 1 : 0
            stepPhase = (frameIndex % 4 < 2) ? 1 : -1
        case .waving:
            happyEyes = true
            bobY = (frameIndex % 2 == 1) ? 1 : 0
            waveArmUp = (frameIndex % 2 == 1)
        case .jumping:
            let heights = [0, 2, 4, 2, 0]
            bobY = heights[frameIndex % heights.count]
            happyEyes = (bobY >= 2)
        case .failed:
            dizzyEyes = true
            shiftX = (frameIndex % 2 == 0) ? -1 : 1
        case .waiting:
            bobY = (frameIndex % 3 == 1) ? 1 : 0
            facingDir = (frameIndex < 3) ? -1 : 1
        case .running:
            bobY = (frameIndex % 2 == 0) ? 0 : 1
            stepPhase = (frameIndex % 2 == 0) ? 1 : -1
        case .review:
            happyEyes = true
            bobY = (frameIndex == 1 || frameIndex == 2) ? 1 : 0
        }

        // 1. Subtle ground contact shadow
        let shadowShrink = bobY >= 3 ? 2 : (bobY >= 1 ? 1 : 0)
        fillRect(6 + shadowShrink, 0, 12 - shadowShrink * 2, 1, pal.outline, alpha: 0.28)

        let bx = 6 + shiftX
        let by = 3 + bobY

        // 2. Tiny pixel feet (animated stride)
        let leftFootY = max(1, by - 2 + (stepPhase > 0 ? 1 : 0))
        let rightFootY = max(1, by - 2 + (stepPhase < 0 ? 1 : 0))
        fillRect(bx + 2, leftFootY, 3, 2, pal.outline)
        px(bx + 3, leftFootY, pal.bodyShadow)
        fillRect(bx + 7, rightFootY, 3, 2, pal.outline)
        px(bx + 8, rightFootY, pal.bodyShadow)

        // 3. Rounded retro companion torso/head silhouette (12x12)
        // Outer outline
        fillRect(bx + 1, by, 10, 1, pal.outline)
        fillRect(bx, by + 1, 12, 10, pal.outline)
        fillRect(bx + 1, by + 11, 10, 1, pal.outline)
        fillRect(bx + 2, by + 12, 8, 1, pal.outline)

        // Body fill with 16-bit highlight & bottom shade
        fillRect(bx + 1, by + 1, 10, 10, pal.body)
        fillRect(bx + 2, by + 11, 8, 1, pal.bodyLight)
        fillRect(bx + 2, by + 10, 8, 1, pal.bodyLight)
        fillRect(bx + 1, by + 1, 10, 2, pal.bodyShadow)

        // Little cute pixel ears / side pods
        fillRect(bx - 1, by + 5, 1, 3, pal.outline)
        fillRect(bx + 12, by + 5, 1, 3, pal.outline)

        // 4. Bouncing antenna on top
        let antX = bx + 5 + facingDir
        let antBaseY = by + 13
        fillRect(antX, antBaseY, 2, 2, pal.outline)
        let orbColor: BotRGB = {
            switch animation {
            case .failed: return pal.alertRed
            case .review, .jumping: return pal.sparkGold
            case .running: return (frameIndex % 2 == 0) ? pal.sparkCyan : pal.sparkGold
            default: return pal.bodyLight
            }
        }()
        fillRect(antX - 1, antBaseY + 2, 4, 2, pal.outline)
        fillRect(antX, antBaseY + 2, 2, 2, orbColor)

        // 5. Cream visor face plate (8x6)
        let fx = bx + 2 + facingDir
        let fy = by + 3
        fillRect(fx, fy, 8, 6, pal.face)
        fillRect(fx, fy, 8, 1, pal.faceShade)

        // Cheeks
        px(fx, fy + 1, pal.cheek)
        px(fx + 7, fy + 1, pal.cheek)

        // 6. Expressive pixel eyes
        let leftEyeX = fx + 1
        let rightEyeX = fx + 5
        let eyeY = fy + 2

        if dizzyEyes {
            // X X eyes
            px(leftEyeX, eyeY, pal.alertRed)
            px(leftEyeX + 1, eyeY + 1, pal.alertRed)
            px(leftEyeX + 1, eyeY, pal.alertRed)
            px(leftEyeX, eyeY + 1, pal.alertRed)
            px(rightEyeX, eyeY, pal.alertRed)
            px(rightEyeX + 1, eyeY + 1, pal.alertRed)
            px(rightEyeX + 1, eyeY, pal.alertRed)
            px(rightEyeX, eyeY + 1, pal.alertRed)
        } else if happyEyes {
            // ^ ^ eyes
            px(leftEyeX, eyeY + 1, pal.eye)
            px(leftEyeX + 1, eyeY + 2, pal.eye)
            px(leftEyeX + 2, eyeY + 1, pal.eye)
            px(rightEyeX - 1, eyeY + 1, pal.eye)
            px(rightEyeX, eyeY + 2, pal.eye)
            px(rightEyeX + 1, eyeY + 1, pal.eye)
        } else if blink {
            fillRect(leftEyeX, eyeY + 1, 2, 1, pal.eye)
            fillRect(rightEyeX, eyeY + 1, 2, 1, pal.eye)
        } else {
            fillRect(leftEyeX, eyeY, 2, 3, pal.eye)
            px(leftEyeX, eyeY + 2, pal.eyeShine)
            fillRect(rightEyeX, eyeY, 2, 3, pal.eye)
            px(rightEyeX, eyeY + 2, pal.eyeShine)
        }

        // 7. Little arms / waving / working keyboard prop
        if animation == .waving {
            let armY = waveArmUp ? (by + 8) : (by + 6)
            fillRect(bx + 12, armY, 3, 2, pal.outline)
            px(bx + 13, armY, pal.bodyLight)
            px(bx + 14, armY + 1, pal.face)
        } else if animation == .running {
            // Little floating pixel code sparks alternating left/right
            let s1Y = by + 10 + (frameIndex % 3)
            let s2Y = by + 11 + ((frameIndex + 1) % 3)
            px(bx - 2, s1Y, pal.sparkCyan)
            px(bx + 13, s2Y, pal.sparkGold)
            // Typing hands
            let lHand = (frameIndex % 2 == 0) ? by + 3 : by + 4
            let rHand = (frameIndex % 2 == 0) ? by + 4 : by + 3
            fillRect(bx - 1, lHand, 2, 2, pal.outline)
            px(bx, lHand, pal.bodyLight)
            fillRect(bx + 11, rHand, 2, 2, pal.outline)
            px(bx + 11, rHand, pal.bodyLight)
        } else if animation == .waiting {
            // Floating waiting dots above right shoulder
            let dotPhase = frameIndex % 3
            px(bx + 13, by + 13, dotPhase == 0 ? pal.sparkGold : pal.outline)
            px(bx + 15, by + 13, dotPhase == 1 ? pal.sparkGold : pal.outline)
            px(bx + 17, by + 13, dotPhase == 2 ? pal.sparkGold : pal.outline)
        } else if animation == .failed {
            // Tiny red exclamation mark
            fillRect(bx + 14, by + 11, 2, 3, pal.alertRed)
            fillRect(bx + 14, by + 9, 2, 1, pal.alertRed)
        } else if animation == .review {
            // Floating pixel star / done sparkle
            let starY = by + 13 + (frameIndex % 2)
            px(bx + 14, starY, pal.okGreen)
            px(bx + 13, starY + 1, pal.sparkGold)
            px(bx + 15, starY + 1, pal.sparkGold)
            px(bx + 14, starY + 2, pal.okGreen)
        } else if animation == .jumping && bobY >= 2 {
            px(bx - 2, by + 12, pal.sparkGold)
            px(bx + 14, by + 13, pal.sparkCyan)
        }

        return ctx.makeImage()
    }

    private static func makeEmptyImage() -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: frameWidth,
            height: frameHeight,
            bitsPerComponent: 8,
            bytesPerRow: frameWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }
}
