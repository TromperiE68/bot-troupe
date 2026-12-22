import CoreGraphics
import Foundation

public enum ProceduralHeadgearStyle: Int, CaseIterable, Sendable {
    case catEars = 0
    case ahoge = 1
    case headphones = 2
    case beretCap = 3

    public static func style(for botId: String) -> ProceduralHeadgearStyle {
        let idx = Int(StableHash.fnv1a64("headgear|\(botId)") % UInt64(allCases.count))
        return allCases[idx]
    }

    public static func style(for harness: HarnessID) -> ProceduralHeadgearStyle {
        harness.defaultHeadgear
    }
}

/// Pure CoreGraphics procedural 16-bit pixel companion generator.
/// Provides zero-asset rendering across all 9 base animations with distinct original silhouettes,
/// palettes, outlines, and props for all seven first-class harnesses (plus Orca and external fallback).
public enum ProceduralPetGenerator {
    public static let gridWidth: Int = 24
    public static let gridHeight: Int = 26
    public static let pixelScale: Int = 4
    public static let frameWidth: Int = gridWidth * pixelScale   // 96 px
    public static let frameHeight: Int = gridHeight * pixelScale // 104 px

    public static func generatePack(for profile: BotProfile) -> LoadedPetPack {
        if profile.source != "orca-named",
           profile.source != "proxy",
           profile.source != "guide",
           HarnessIdNormalizer.orcaNamedBotSlug(from: profile.id) == nil,
           let harness = HarnessIdNormalizer.normalize(profile.id),
           harness.isFirstClass {
            return generatePack(
                for: harness,
                accentColorHex: profile.accentColorHex,
                outlineColorHex: nil,
                displayName: profile.displayName
            )
        }

        return buildPack(
            id: "procedural-\(profile.id)",
            displayName: "\(profile.displayName) (Built-in Pixel)",
            accent: profile.accentColor,
            outline: BotRGB(hex: 0x231E30),
            trim: nil,
            headgear: ProceduralHeadgearStyle.style(for: profile.id),
            harness: nil,
            metadata: nil
        )
    }

    /// Generates an original procedural pixel companion tailored to `harness`.
    /// Prioritizes valid caller-supplied `accentColorHex` / `outlineColorHex` (e.g. from pack metadata),
    /// falling back cleanly to the harness's built-in palette and outline.
    public static func generatePack(
        for harness: HarnessID,
        accentColorHex: String? = nil,
        outlineColorHex: String? = nil,
        displayName: String? = nil
    ) -> LoadedPetPack {
        let resolvedAccentHex = accentColorHex.flatMap { BotRGB(hexString: $0)?.hexString } ?? harness.defaultAccentColorHex
        let resolvedOutlineHex = outlineColorHex.flatMap { BotRGB(hexString: $0)?.hexString } ?? HarnessIdNormalizer.defaultOutlineHex(for: harness)
        let trimRGB = BotRGB(hexString: HarnessIdNormalizer.defaultTrimHex(for: harness))
        let resolvedAccent = BotRGB(hexString: resolvedAccentHex) ?? BotRGB(hex: 0x6C9BD2)
        let resolvedOutline = BotRGB(hexString: resolvedOutlineHex) ?? BotRGB(hex: 0x231E30)
        let label = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (label?.isEmpty == false) ? label! : harness.displayName
        let meta = PetManifestMetadata(
            harness: harness.rawValue,
            integrationKey: harness.integrationKey,
            logicalFrame: PetFrameSize(width: gridWidth, height: gridHeight),
            pixelScale: pixelScale,
            outlineColor: resolvedOutlineHex,
            accentColor: resolvedAccentHex
        )

        return buildPack(
            id: "procedural-\(harness.rawValue)",
            displayName: "\(title) (Built-in Pixel)",
            accent: resolvedAccent,
            outline: resolvedOutline,
            trim: trimRGB,
            headgear: ProceduralHeadgearStyle.style(for: harness),
            harness: harness,
            metadata: meta
        )
    }

    private static func buildPack(
        id: String,
        displayName: String,
        accent: BotRGB,
        outline: BotRGB,
        trim: BotRGB?,
        headgear: ProceduralHeadgearStyle,
        harness: HarnessID?,
        metadata: PetManifestMetadata?
    ) -> LoadedPetPack {
        var framesByAnimation: [PetAnimationName: [CGImage]] = [:]
        var durationsByAnimation: [PetAnimationName: [Double]] = [:]
        var animationSpecs: [String: PetAnimationSpec] = [:]

        for anim in PetAnimationName.allCases {
            let durations = StageStateMachine.defaultDurations(for: anim)
            var frames: [CGImage] = []
            frames.reserveCapacity(durations.count)
            for idx in 0..<durations.count {
                if let img = renderFrame(
                    animation: anim,
                    frameIndex: idx,
                    accent: accent,
                    outline: outline,
                    trim: trim,
                    headgear: headgear,
                    harness: harness
                ) {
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
            id: id,
            displayName: displayName,
            description: "Built-in original procedural 16-bit pixel companion",
            spritesheetPath: "procedural",
            frame: PetFrameSize(width: frameWidth, height: frameHeight),
            fps: 8.0,
            defaultAnimation: "idle",
            animations: animationSpecs,
            metadata: metadata
        )

        return LoadedPetPack(
            id: manifest.id,
            directoryName: "procedural",
            bundlePath: "",
            isProcedural: true,
            source: .procedural(harness),
            manifest: manifest,
            sheet: fallbackSheet,
            framesByAnimation: framesByAnimation,
            durationsByAnimation: durationsByAnimation
        )
    }

    private struct PixelPalette {
        let outline: BotRGB
        let body: BotRGB
        let bodyLight: BotRGB
        let bodyShadow: BotRGB
        let capTrim: BotRGB
        let face = BotRGB(hex: 0xFFFDF5)
        let faceShade = BotRGB(hex: 0xEAE3D2)
        let cheek = BotRGB(hex: 0xF299A8)
        let earInner = BotRGB(hex: 0xF5B5C2)
        let eye: BotRGB
        let eyeShine = BotRGB(hex: 0xFFFFFF)
        let sparkGold = BotRGB(hex: 0xF6C945)
        let sparkCyan = BotRGB(hex: 0x5CE1E6)
        let alertRed = BotRGB(hex: 0xE55353)
        let okGreen = BotRGB(hex: 0x54C77B)

        init(accent: BotRGB, outline: BotRGB, trim: BotRGB?) {
            self.outline = outline
            self.eye = outline
            self.body = accent
            self.bodyLight = accent.mixed(with: BotRGB(hex: 0xFFFFFF), factor: 0.38)
            self.bodyShadow = accent.mixed(with: outline, factor: 0.30)
            self.capTrim = trim ?? accent.mixed(with: BotRGB(hex: 0xFFF3C4), factor: 0.55)
        }
    }

    private static func renderFrame(
        animation: PetAnimationName,
        frameIndex: Int,
        accent: BotRGB,
        outline: BotRGB,
        trim: BotRGB?,
        headgear: ProceduralHeadgearStyle,
        harness: HarnessID?
    ) -> CGImage? {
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

        let pal = PixelPalette(accent: accent, outline: outline, trim: trim)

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

        var bobY = 0
        var shiftX = 0
        var facingDir = 0
        var blink = false
        var happyEyes = false
        var dizzyEyes = false
        var stepPhase = 0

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
            // Stationary office/work rhythm (distinct from directional runningRight/runningLeft stride).
            bobY = (frameIndex % 2 == 0) ? 0 : 1
            stepPhase = (frameIndex % 2 == 0) ? 1 : -1
        case .review:
            happyEyes = true
            bobY = (frameIndex == 1 || frameIndex == 2) ? 1 : 0
        }

        let shadowShrink = bobY >= 3 ? 2 : (bobY >= 1 ? 1 : 0)
        fillRect(6 + shadowShrink, 0, 12 - shadowShrink * 2, 1, pal.outline, alpha: 0.28)

        let bx = 6 + shiftX
        let by = 3 + bobY

        // Feet
        let leftFootY = max(1, by - 2 + (stepPhase > 0 ? 1 : 0))
        let rightFootY = max(1, by - 2 + (stepPhase < 0 ? 1 : 0))
        fillRect(bx + 2, leftFootY, 3, 2, pal.outline)
        px(bx + 3, leftFootY, pal.bodyShadow)
        fillRect(bx + 7, rightFootY, 3, 2, pal.outline)
        px(bx + 8, rightFootY, pal.bodyShadow)

        // Rounded torso / head shell
        fillRect(bx + 1, by, 10, 1, pal.outline)
        fillRect(bx, by + 1, 12, 10, pal.outline)
        fillRect(bx + 1, by + 11, 10, 1, pal.outline)
        fillRect(bx + 2, by + 12, 8, 1, pal.outline)

        fillRect(bx + 1, by + 1, 10, 10, pal.body)
        fillRect(bx + 2, by + 11, 8, 1, pal.bodyLight)
        fillRect(bx + 2, by + 10, 8, 1, pal.bodyLight)
        fillRect(bx + 1, by + 1, 10, 2, pal.bodyShadow)

        // Side nubs (or headphone earcups)
        if headgear == .headphones {
            fillRect(bx - 2, by + 4, 2, 5, pal.outline)
            fillRect(bx - 1, by + 5, 1, 3, pal.capTrim)
            fillRect(bx + 12, by + 4, 2, 5, pal.outline)
            fillRect(bx + 12, by + 5, 1, 3, pal.capTrim)
            fillRect(bx + 1, by + 12, 10, 1, pal.outline)
            fillRect(bx + 2, by + 13, 8, 2, pal.outline)
            fillRect(bx + 3, by + 13, 6, 1, pal.capTrim)
        } else {
            fillRect(bx - 1, by + 5, 1, 3, pal.outline)
            fillRect(bx + 12, by + 5, 1, 3, pal.outline)
        }

        // Distinct per-bot pixel headgear
        let orbColor: BotRGB = {
            switch animation {
            case .failed: return pal.alertRed
            case .review, .jumping: return pal.sparkGold
            case .running: return (frameIndex % 2 == 0) ? pal.sparkCyan : pal.sparkGold
            default: return pal.capTrim
            }
        }()

        switch headgear {
        case .catEars:
            fillRect(bx + 1, by + 12, 3, 2, pal.outline)
            px(bx + 2, by + 14, pal.outline)
            px(bx + 2, by + 12, pal.earInner)
            px(bx + 2, by + 13, pal.bodyLight)
            fillRect(bx + 8, by + 12, 3, 2, pal.outline)
            px(bx + 9, by + 14, pal.outline)
            px(bx + 9, by + 12, pal.earInner)
            px(bx + 9, by + 13, pal.bodyLight)
            px(bx + 5, by + 11, orbColor)
            px(bx + 6, by + 11, orbColor)

        case .ahoge:
            let sway = (frameIndex % 2 == 0) ? 0 : 1
            let antX = bx + 5 + facingDir
            let antBaseY = by + 13
            fillRect(antX, antBaseY, 2, 2, pal.outline)
            px(antX + sway, antBaseY + 2, pal.outline)
            fillRect(antX + sway - 1, antBaseY + 3, 4, 2, pal.outline)
            fillRect(antX + sway, antBaseY + 3, 2, 1, orbColor)

        case .headphones:
            px(bx + 5 + facingDir, by + 14, orbColor)
            px(bx + 6 + facingDir, by + 14, orbColor)

        case .beretCap:
            fillRect(bx + 1, by + 12, 10, 2, pal.outline)
            fillRect(bx + 2, by + 14, 8, 2, pal.outline)
            fillRect(bx + 2, by + 12, 8, 1, pal.capTrim)
            fillRect(bx + 3, by + 13, 6, 2, pal.bodyShadow)
            fillRect(bx + 4, by + 14, 4, 1, pal.bodyLight)
            fillRect(bx + 5 + facingDir, by + 16, 2, 1, orbColor)
        }

        // Original harness-specific geometric props so all 7 fallback companions remain unmistakable.
        if let harness {
            drawHarnessEmblem(
                harness: harness,
                bx: bx,
                by: by,
                frameIndex: frameIndex,
                pal: pal,
                px: px,
                fillRect: fillRect
            )
        }

        // Face plate
        let fx = bx + 2 + facingDir
        let fy = by + 3
        fillRect(fx, fy, 8, 6, pal.face)
        fillRect(fx, fy, 8, 1, pal.faceShade)

        // Rosy cheeks
        px(fx, fy + 1, pal.cheek)
        px(fx + 7, fy + 1, pal.cheek)

        // Symmetric eyes inside 8px face (`fx+0 ... fx+7`)
        let leftEyeX = fx + 1
        let rightEyeX = fx + 5
        let eyeY = fy + 2

        if dizzyEyes {
            px(leftEyeX, eyeY, pal.alertRed)
            px(leftEyeX + 1, eyeY + 1, pal.alertRed)
            px(leftEyeX + 1, eyeY, pal.alertRed)
            px(leftEyeX, eyeY + 1, pal.alertRed)
            px(rightEyeX, eyeY, pal.alertRed)
            px(rightEyeX + 1, eyeY + 1, pal.alertRed)
            px(rightEyeX + 1, eyeY, pal.alertRed)
            px(rightEyeX, eyeY + 1, pal.alertRed)
        } else if happyEyes {
            px(fx, eyeY + 1, pal.eye)
            px(fx + 1, eyeY + 2, pal.eye)
            px(fx + 2, eyeY + 1, pal.eye)
            px(fx + 5, eyeY + 1, pal.eye)
            px(fx + 6, eyeY + 2, pal.eye)
            px(fx + 7, eyeY + 1, pal.eye)
        } else if blink {
            fillRect(leftEyeX, eyeY + 1, 2, 1, pal.eye)
            fillRect(rightEyeX, eyeY + 1, 2, 1, pal.eye)
        } else {
            fillRect(leftEyeX, eyeY, 2, 3, pal.eye)
            px(leftEyeX, eyeY + 2, pal.eyeShine)
            fillRect(rightEyeX, eyeY, 2, 3, pal.eye)
            px(rightEyeX, eyeY + 2, pal.eyeShine)
        }

        // State accents (keeps `runningRight`/`runningLeft` kinetic stride separate from `running` office pose)
        if animation == .waving {
            let armLift = [0, 2, 3, 1][frameIndex % 4]
            let armY = by + 6 + armLift
            fillRect(bx + 12, armY, 3, 2, pal.outline)
            px(bx + 13, armY, pal.bodyLight)
            px(bx + 14, armY + 1, pal.face)
            fillRect(bx - 1, by + 3, 2, 2, pal.outline)
            px(bx, by + 3, pal.bodyLight)
            let sparkX = (frameIndex % 2 == 0) ? bx + 15 : bx + 14
            let sparkY = armY + 3
            px(sparkX, sparkY, frameIndex % 2 == 0 ? pal.sparkGold : pal.sparkCyan)
        } else if animation == .runningRight || animation == .runningLeft {
            if frameIndex % 2 == 0 {
                let dustX = (animation == .runningRight) ? (bx - 2) : (bx + 13)
                px(dustX, 1, pal.faceShade, alpha: 0.72)
                px(dustX + (animation == .runningRight ? -1 : 1), 2, pal.faceShade, alpha: 0.45)
            }
        } else if animation == .running {
            let phase = frameIndex % 3
            let s1Y = by + 9 + phase
            let s2Y = by + 10 + ((phase + 1) % 3)
            let leftSparkColor = (frameIndex % 2 == 0) ? pal.sparkCyan : pal.sparkGold
            let rightSparkColor = (frameIndex % 2 == 0) ? pal.sparkGold : pal.sparkCyan
            px(bx - 2, s1Y, leftSparkColor)
            px(bx + 13, s2Y, rightSparkColor)
            if frameIndex % 2 == 1 {
                px(bx - 3, s1Y - 1, rightSparkColor, alpha: 0.70)
                px(bx + 14, s2Y + 1, leftSparkColor, alpha: 0.70)
            }
            let lHand = (frameIndex % 2 == 0) ? by + 3 : by + 5
            let rHand = (frameIndex % 2 == 0) ? by + 5 : by + 3
            fillRect(bx - 1, lHand, 2, 2, pal.outline)
            px(bx, lHand, pal.bodyLight)
            fillRect(bx + 11, rHand, 2, 2, pal.outline)
            px(bx + 11, rHand, pal.bodyLight)
            // Subtle miniature desk card bar in front of torso for stationary office work pose.
            fillRect(bx + 3, by + 1, 6, 1, pal.faceShade)
            px(bx + 4 + (frameIndex % 4), by + 1, pal.capTrim)
        } else if animation == .waiting {
            let dotPhase = frameIndex % 3
            for idx in 0..<3 {
                let isLit = (dotPhase == idx)
                let dx = bx + 13 + idx * 2
                let dy = by + 13 + (isLit ? 1 : 0)
                px(dx, dy, isLit ? pal.sparkGold : pal.outline)
            }
        } else if animation == .failed {
            let alertLift = (frameIndex % 2 == 0) ? 0 : 1
            fillRect(bx + 13, by + 11 + alertLift, 2, 3, pal.alertRed)
            fillRect(bx + 13, by + 9 + alertLift, 2, 1, pal.alertRed)
            px(bx - 2, by + 9 - (frameIndex % 2), pal.sparkCyan, alpha: 0.85)
        } else if animation == .review {
            let starOffset = frameIndex % 2
            let rightStarY = by + 12 + starOffset
            px(bx + 14, rightStarY, pal.okGreen)
            px(bx + 13, rightStarY + 1, pal.sparkGold)
            px(bx + 15, rightStarY + 1, pal.sparkGold)
            px(bx + 14, rightStarY + 2, pal.okGreen)
            px(bx + 14, rightStarY + 1, pal.eyeShine)

            let leftStarY = by + 13 - starOffset
            px(bx - 2, leftStarY, frameIndex % 3 == 0 ? pal.sparkGold : pal.sparkCyan)
            if frameIndex % 2 == 0 {
                px(bx - 3, leftStarY + 1, pal.sparkGold, alpha: 0.78)
                px(bx - 1, leftStarY + 1, pal.sparkGold, alpha: 0.78)
                px(bx - 2, leftStarY + 2, pal.sparkCyan, alpha: 0.78)
            }

            let cheerY = by + 6 + starOffset
            fillRect(bx - 1, cheerY, 2, 2, pal.outline)
            px(bx, cheerY, pal.bodyLight)
            fillRect(bx + 11, cheerY, 2, 2, pal.outline)
            px(bx + 11, cheerY, pal.bodyLight)
        } else if animation == .jumping {
            let phase = frameIndex % 5
            if phase == 0 || phase == 4 {
                px(bx - 1, 1, pal.faceShade, alpha: 0.78)
                px(bx - 2, 1, pal.faceShade, alpha: 0.45)
                px(bx + 12, 1, pal.faceShade, alpha: 0.78)
                px(bx + 13, 1, pal.faceShade, alpha: 0.45)
                fillRect(bx - 1, by + 3, 2, 2, pal.outline)
                px(bx, by + 3, pal.bodyLight)
                fillRect(bx + 11, by + 3, 2, 2, pal.outline)
                px(bx + 11, by + 3, pal.bodyLight)
            } else if phase == 2 {
                fillRect(bx - 1, by + 7, 2, 2, pal.outline)
                px(bx, by + 8, pal.bodyLight)
                fillRect(bx + 11, by + 7, 2, 2, pal.outline)
                px(bx + 11, by + 8, pal.bodyLight)
                px(bx - 2, by + 11, pal.sparkGold)
                px(bx - 3, by + 10, pal.sparkCyan, alpha: 0.75)
                px(bx + 13, by + 12, pal.sparkCyan)
                px(bx + 14, by + 11, pal.sparkGold, alpha: 0.75)
            } else {
                fillRect(bx - 1, by + 5, 2, 2, pal.outline)
                px(bx, by + 6, pal.bodyLight)
                fillRect(bx + 11, by + 5, 2, 2, pal.outline)
                px(bx + 11, by + 6, pal.bodyLight)
                px(bx + 2, max(1, by - 2), pal.sparkCyan, alpha: 0.65)
                px(bx + 9, max(1, by - 2), pal.sparkGold, alpha: 0.65)
                px(bx - 2, by + 12, pal.sparkGold)
                px(bx + 14, by + 13, pal.sparkCyan)
            }
        }

        return ctx.makeImage()
    }

    private static func drawHarnessEmblem(
        harness: HarnessID,
        bx: Int,
        by: Int,
        frameIndex: Int,
        pal: PixelPalette,
        px: (Int, Int, BotRGB, Double) -> Void,
        fillRect: (Int, Int, Int, Int, BotRGB, Double) -> Void
    ) {
        // Generic abstract pixel chest/corner pips so each fallback silhouette differs cleanly
        // without coupling procedural fallback art to any specific shipped pack concept.
        switch harness {
        case .claudeCode:
            fillRect(bx + 4, by + 1, 4, 1, pal.capTrim, 1.0)
            px(bx + 5, by + 2, pal.eyeShine, 1.0)
        case .codex:
            fillRect(bx + 2, by + 10, 8, 1, pal.capTrim, 1.0)
            px(bx + 4, by + 1, pal.capTrim, 1.0)
            px(bx + 7, by + 1, pal.capTrim, 1.0)
        case .deepseekHarness:
            px(bx + 3, by + 1, pal.capTrim, 1.0)
            fillRect(bx + 5, by + 1, 2, 2, pal.capTrim, 1.0)
            px(bx + 8, by + 1, pal.capTrim, 1.0)
        case .antigravity:
            let lift = frameIndex % 2
            px(bx - 2, by + 10 + lift, pal.capTrim, 0.90)
            px(bx + 13, by + 11 - lift, pal.capTrim, 0.90)
        case .cursor:
            fillRect(bx + 13, by + 5 + (frameIndex % 2), 1, 3, pal.capTrim, 1.0)
            px(bx + 5, by + 1, pal.eyeShine, 1.0)
        case .geminiCLI:
            px(bx + 4, by + 1, pal.capTrim, 1.0)
            px(bx + 5, by + 2, pal.eyeShine, 1.0)
            px(bx + 6, by + 1, pal.capTrim, 1.0)
            px(bx + 7, by + 2, pal.capTrim, 1.0)
        case .openCode:
            fillRect(bx + 2, by + 1, 8, 1, pal.faceShade, 1.0)
            px(bx + 2, by + 2, pal.capTrim, 1.0)
            px(bx + 9, by + 2, pal.capTrim, 1.0)
        case .orca:
            fillRect(bx + 3, by + 1, 6, 1, pal.capTrim, 0.9)
            px(bx + 5, by + 2, pal.eyeShine, 0.9)
        case .paseo:
            fillRect(bx + 3, by + 1, 2, 1, pal.capTrim, 1.0)
            fillRect(bx + 7, by + 1, 2, 1, pal.capTrim, 1.0)
            px(bx + 5, by + 2, pal.eyeShine, 1.0)
            px(bx + 6, by + 2, pal.eyeShine, 1.0)
        case .external:
            px(bx + 5, by + 1, pal.capTrim, 0.9)
            px(bx + 6, by + 1, pal.capTrim, 0.9)
        }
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
