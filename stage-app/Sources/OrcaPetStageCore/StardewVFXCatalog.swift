import CoreGraphics
import Foundation
import ImageIO

/// Catalog of all Stardew Valley 16-bit pixel-art VFX assets produced via Nano Banana
/// and bundled/embedded into `OrcaPetStageCore`.
public enum StardewVFXAssetKey: String, CaseIterable, Equatable, Hashable, Sendable {
    // Emote bubbles & error
    case emoteAsking = "emote_asking"
    case emoteThinking1 = "emote_thinking_1"
    case emoteThinking2 = "emote_thinking_2"
    case emoteWaiting1 = "emote_waiting_1"
    case emoteWaiting2 = "emote_waiting_2"
    case emoteError = "emote_error"

    // Cross-bot collaboration hero items
    case collabLetter = "collab_letter"
    case collabScroll = "collab_scroll"
    case collabReplySeal = "collab_reply_seal"
    case collabMedal = "collab_medal"

    // Highlight & sleep status
    case highlightProud = "highlight_proud"
    case highlightDone = "highlight_done"
    case sleepZzz = "sleep_zzz"
    case sleepDoze = "sleep_doze"

    // Locomotion dust & magical impact/trail VFX
    case dustWalk1 = "dust_walk_1"
    case dustDash1 = "dust_dash_1"
    case dustDash2 = "dust_dash_2"
    case fxImpactBurst1 = "fx_impact_burst_1"
    case fxImpactBurst2 = "fx_impact_burst_2"
    case fxStarMote = "fx_star_mote"

    // Daily working mini-props
    case workCoding = "work_coding"
    case workReading = "work_reading"
    case workBusy = "work_busy"
    case workTerminal = "work_terminal"
    case workScan = "work_scan"
    case workCompact = "work_compact"

    public var filename: String {
        "\(rawValue).png"
    }

    /// Expected square pixel dimension of the bundled transparent PNG.
    public var expectedPixelSize: Int {
        switch self {
        case .collabLetter, .collabScroll, .fxImpactBurst1, .fxImpactBurst2:
            return 128
        default:
            return 96
        }
    }

    /// Frame sequence for each of the 19 `StageParticleKind` cases.
    public static func frames(for kind: StageParticleKind) -> [StardewVFXAssetKey] {
        switch kind {
        case .asking:
            return [.emoteAsking]
        case .thought:
            return [.emoteThinking1, .emoteThinking2]
        case .waiting:
            return [.emoteWaiting1, .emoteWaiting2]
        case .error:
            return [.emoteError]
        case .proud:
            return [.highlightProud]
        case .done:
            return [.highlightDone]
        case .zzz:
            return [.sleepZzz]
        case .doze:
            return [.sleepDoze]
        case .walkDust:
            return [.dustWalk1]
        case .dashDust:
            return [.dustDash1, .dustDash2]
        case .coding:
            return [.workCoding]
        case .reading:
            return [.workReading]
        case .busy:
            return [.workBusy]
        case .terminal:
            return [.workTerminal]
        case .scan:
            return [.workScan]
        case .compact:
            return [.workCompact]
        case .collabSend:
            return [.fxStarMote]
        case .collabReady:
            return [.fxStarMote]
        case .collabRecv:
            return [.fxImpactBurst1, .fxImpactBurst2]
        }
    }
}

/// Indicates where an asset's PNG payload was loaded from at runtime.
public enum StardewVFXAssetSource: String, Equatable, Sendable {
    case appBundleResources = "app_bundle_resources"
    case swiftPMBundle = "swiftpm_bundle"
    case embeddedBinary = "embedded_binary"
}

/// Thread-safe, crash-proof Stardew VFX PNG/CGImage loader and cache.
/// Never invokes SwiftPM's `fatalError`-prone `Bundle.module` accessor; safely falls back to
/// binary-embedded PNG payloads so `OrcaPetStage.app` works 100% even when installed by scripts
/// that copy only the compiled executable binary.
public final class StardewVFXAssetStore: @unchecked Sendable {
    public static let shared = StardewVFXAssetStore()

    private let lock = NSLock()
    private var imageCache: [StardewVFXAssetKey: CGImage] = [:]
    private var sourceCache: [StardewVFXAssetKey: StardewVFXAssetSource] = [:]
    private let extraSearchDirectories: [URL]

    public init(extraSearchDirectories: [URL] = []) {
        self.extraSearchDirectories = extraSearchDirectories
    }

    public func clearCache() {
        lock.lock()
        imageCache.removeAll(keepingCapacity: false)
        sourceCache.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    /// Total byte size of all embedded PNG payloads.
    public static var totalEmbeddedBytes: Int {
        StardewVFXAssetKey.allCases.reduce(0) { acc, key in
            acc + (StardewVFXEmbeddedAssets.pngData(forKey: key.rawValue)?.count ?? 0)
        }
    }

    /// Safe non-throwing lookup for an external or SwiftPM-bundled VFX directory (never calls `Bundle.module`).
    public static func candidateResourceDirectories(bundle: Bundle = .main) -> [URL] {
        var dirs: [URL] = []
        let fm = FileManager.default
        if let resURL = bundle.resourceURL {
            dirs.append(resURL.appendingPathComponent("VFX", isDirectory: true))
            dirs.append(
                resURL
                    .appendingPathComponent("OrcaPetStage_OrcaPetStageCore.bundle", isDirectory: true)
                    .appendingPathComponent("VFX", isDirectory: true)
            )
        }
        let bundleRoot = bundle.bundleURL
        dirs.append(
            bundleRoot
                .appendingPathComponent("OrcaPetStage_OrcaPetStageCore.bundle", isDirectory: true)
                .appendingPathComponent("VFX", isDirectory: true)
        )
        if let execDir = bundle.executableURL?.deletingLastPathComponent() {
            dirs.append(
                execDir
                    .appendingPathComponent("OrcaPetStage_OrcaPetStageCore.bundle", isDirectory: true)
                    .appendingPathComponent("VFX", isDirectory: true)
            )
            dirs.append(execDir.appendingPathComponent("VFX", isDirectory: true))
        }
        var unique: [URL] = []
        var seen = Set<String>()
        for dir in dirs {
            let std = dir.standardizedFileURL.path
            if seen.insert(std).inserted, fm.fileExists(atPath: std) {
                unique.append(dir)
            }
        }
        return unique
    }

    public func loadPNGData(for key: StardewVFXAssetKey) -> (data: Data, source: StardewVFXAssetSource)? {
        let fm = FileManager.default

        for dir in extraSearchDirectories {
            let url = dir.appendingPathComponent(key.filename, isDirectory: false)
            if fm.fileExists(atPath: url.path), let data = try? Data(contentsOf: url), !data.isEmpty {
                return (data, .appBundleResources)
            }
        }

        for dir in Self.candidateResourceDirectories() {
            let url = dir.appendingPathComponent(key.filename, isDirectory: false)
            if fm.fileExists(atPath: url.path), let data = try? Data(contentsOf: url), !data.isEmpty {
                let isSwiftPM = dir.path.contains(".bundle")
                return (data, isSwiftPM ? .swiftPMBundle : .appBundleResources)
            }
        }

        if let data = StardewVFXEmbeddedAssets.pngData(forKey: key.rawValue), !data.isEmpty {
            return (data, .embeddedBinary)
        }
        return nil
    }

    public func image(for key: StardewVFXAssetKey) -> CGImage? {
        lock.lock()
        if let cached = imageCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let loaded = loadPNGData(for: key),
              let decoded = Self.decodePNG(loaded.data) else {
            return nil
        }

        lock.lock()
        imageCache[key] = decoded
        sourceCache[key] = loaded.source
        lock.unlock()
        return decoded
    }

    public func loadedSource(for key: StardewVFXAssetKey) -> StardewVFXAssetSource? {
        _ = image(for: key)
        lock.lock()
        let src = sourceCache[key]
        lock.unlock()
        return src
    }

    public static func decodePNG(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

/// One sprite layer scheduled to draw for a pet's active VFX state.
public struct StardewVFXDrawLayer: Equatable, Sendable {
    public let asset: StardewVFXAssetKey
    public let rect: CGRect
    public let alpha: CGFloat
    public let rotationRad: CGFloat
    public let mirrored: Bool

    public init(
        asset: StardewVFXAssetKey,
        rect: CGRect,
        alpha: CGFloat = 1.0,
        rotationRad: CGFloat = 0.0,
        mirrored: Bool = false
    ) {
        self.asset = asset
        self.rect = rect
        self.alpha = min(max(alpha, 0.0), 1.0)
        self.rotationRad = rotationRad
        self.mirrored = mirrored
    }
}

/// Pure, deterministic layout & animation planner for pet-attached Stardew Valley VFX.
/// Guarantees every layer stays strictly inside `viewBounds`, never covers the pet's face,
/// avoids collisions with both top-right activity badges and top-left `×N` session badges,
/// keeps all tail-bearing emote bubbles strictly pointing toward the bot, and aligns locomotion
/// dust direction with the bot's actual movement direction.
public enum StardewVFXLayoutPlanner {
    /// Quantized animation tick bucket per particle kind so idle/calm states stay ultra-low-CPU.
    /// Respects `activityLevel` cadence scaling (`.off` freezes at 0; `.medium` default is restrained).
    public static func animationBucket(
        for kind: StageParticleKind,
        now: Double,
        activityLevel: AnimationActivityLevel = .medium
    ) -> Int {
        guard !activityLevel.isStaticOff else { return 0 }
        let safeNow = now.isFinite ? max(0.0, now) : 0.0
        let baseRate: Double = {
            switch kind {
            case .dashDust, .collabSend, .collabRecv:
                return 8.0
            case .asking, .proud, .done, .error, .collabReady, .walkDust:
                return 6.0
            case .coding, .busy, .terminal, .scan, .compact, .reading:
                return 4.0
            case .thought, .waiting:
                return 3.0
            case .zzz, .doze:
                return 2.5
            }
        }()
        let scaledRate = max(1.0, baseRate * activityLevel.cadenceScale)
        return Int(floor(safeNow * scaledRate))
    }

    public static func planLayers(
        kind: StageParticleKind,
        baseRect: CGRect,
        viewBounds: CGRect,
        hasActivityBadge: Bool,
        hasSessionCountBadge: Bool,
        facingMirrored: Bool,
        facingLeft: Bool? = nil,
        activityLevel: AnimationActivityLevel = .medium,
        now: Double
    ) -> [StardewVFXDrawLayer] {
        guard !activityLevel.isStaticOff else { return [] }
        let rawT = now.isFinite ? now : 0.0
        let cadence = max(0.25, activityLevel.cadenceScale)
        let amp = CGFloat(max(0.25, activityLevel.motionAmplitudeScale))
        let t = rawT * cadence
        let scale = max(0.70, min(1.50, baseRect.width / 96.0))
        let frames = StardewVFXAssetKey.frames(for: kind)
        let isFacingLeft = facingLeft ?? facingMirrored

        func clampedRect(centerX: CGFloat, centerY: CGFloat, size: CGFloat) -> CGRect {
            let s = min(size, min(viewBounds.width - 2.0, viewBounds.height - 2.0))
            let minX = viewBounds.minX + 1.0
            let maxX = max(minX, viewBounds.maxX - s - 1.0)
            let minY = viewBounds.minY + 1.0
            let maxY = max(minY, viewBounds.maxY - s - 1.0)
            let x = min(max(centerX - s * 0.5, minX), maxX).rounded()
            let y = min(max(centerY - s * 0.5, minY), maxY).rounded()
            return CGRect(x: x, y: y, width: s.rounded(), height: s.rounded())
        }

        // Safe upper anchor for non-directional or mirror-capable emotes away from badges.
        let emoteAnchorX: CGFloat = {
            if !hasSessionCountBadge {
                return baseRect.minX + baseRect.width * 0.16
            }
            return hasActivityBadge ? baseRect.midX : (baseRect.maxX - baseRect.width * 0.16)
        }()
        let emoteAnchorY: CGFloat = baseRect.maxY + 4.0 * scale

        // Tail-bearing emote placement:
        // All bundled tail bubbles (`emote_thinking_1/2`, `emote_waiting_1/2`, `emote_asking`) have
        // their native tail/dots on the BOTTOM-LEFT (↙), pointing down-left toward a bot on their left.
        // - For symmetric bubbles (`allowMirror == true`), when anchored on the bot's LEFT (`x < midX`),
        //   mirroring flips the tail to BOTTOM-RIGHT (↘) so it strictly points at the bot's head.
        //   When anchored on or right of `midX`, keep unmirrored (`mirrored = false`) so ↙ points at the bot.
        // - For asymmetric glyph bubbles (`emote_asking` with `?`, `allowMirror == false`), ALWAYS anchor
        //   on the bot's RIGHT (`x > midX`) with `mirrored = false` so `?` stays upright and ↙ points at the bot.
        func tailEmotePlacement(allowMirror: Bool) -> (x: CGFloat, y: CGFloat, mirrored: Bool) {
            if !allowMirror {
                if !hasActivityBadge {
                    return (baseRect.maxX - baseRect.width * 0.16, emoteAnchorY, false)
                }
                return (baseRect.midX + baseRect.width * 0.14, baseRect.maxY + 7.0 * scale, false)
            }
            if !hasSessionCountBadge {
                return (baseRect.minX + baseRect.width * 0.16, emoteAnchorY, true)
            }
            if !hasActivityBadge {
                return (baseRect.maxX - baseRect.width * 0.16, emoteAnchorY, false)
            }
            return (baseRect.midX + baseRect.width * 0.10, baseRect.maxY + 6.0 * scale, false)
        }

        // Tasteful flank anchor for daily work props (keeps face, top-right badge & top-left ×N clear).
        let workFlankX: CGFloat = baseRect.minX + 3.0 * scale
        let workFlankY: CGFloat = hasSessionCountBadge
            ? (baseRect.minY + baseRect.height * 0.52)
            : (baseRect.minY + baseRect.height * 0.64)

        switch kind {
        case .asking:
            let pos = tailEmotePlacement(allowMirror: false)
            let bob = CGFloat(abs(sin(t * 4.4))) * 3.8 * scale * amp
            let pulse = 1.0 + CGFloat(sin(t * 4.4)) * 0.05 * amp
            let sz = 32.0 * scale * pulse
            let r = clampedRect(centerX: pos.x, centerY: pos.y + bob, size: sz)
            let tilt = CGFloat(sin(t * 4.4)) * 0.05 * amp
            return [StardewVFXDrawLayer(asset: .emoteAsking, rect: r, alpha: 0.98, rotationRad: tilt, mirrored: pos.mirrored)]

        case .thought:
            let pos = tailEmotePlacement(allowMirror: true)
            let frameIdx = Int(floor(t / 0.70)) % frames.count
            let bob = CGFloat(sin(t * 2.0)) * 2.2 * scale * amp
            let sz = 32.0 * scale
            let r = clampedRect(centerX: pos.x, centerY: pos.y + bob, size: sz)
            return [StardewVFXDrawLayer(asset: frames[frameIdx], rect: r, alpha: 0.96, rotationRad: 0.0, mirrored: pos.mirrored)]

        case .waiting:
            let pos = tailEmotePlacement(allowMirror: true)
            let frameIdx = Int(floor(t / 0.65)) % frames.count
            let bob = CGFloat(sin(t * 2.2)) * 1.8 * scale * amp
            let sz = 30.0 * scale
            let r = clampedRect(centerX: pos.x, centerY: pos.y + bob, size: sz)
            return [StardewVFXDrawLayer(asset: frames[frameIdx], rect: r, alpha: 0.95, rotationRad: 0.0, mirrored: pos.mirrored)]

        case .error:
            let shake = CGFloat(sin(t * 13.0)) * 1.8 * scale * amp
            let bob = CGFloat(abs(sin(t * 5.0))) * 2.2 * scale * amp
            let sz = 32.0 * scale
            let r = clampedRect(centerX: emoteAnchorX + shake, centerY: emoteAnchorY + bob, size: sz)
            let tilt = CGFloat(sin(t * 11.0)) * 0.06 * amp
            return [StardewVFXDrawLayer(asset: .emoteError, rect: r, alpha: 0.98, rotationRad: tilt)]

        case .proud:
            let bob = CGFloat(abs(sin(t * 4.4))) * 3.5 * scale * amp
            let crownSize = 31.0 * scale * (1.0 + CGFloat(sin(t * 4.4)) * 0.04 * amp)
            let crownRect = clampedRect(centerX: baseRect.midX, centerY: baseRect.maxY + 5.0 * scale + bob, size: crownSize)
            let sparkAlpha = 0.65 + 0.35 * CGFloat(abs(sin(t * 4.8)))
            let sparkRect = clampedRect(
                centerX: baseRect.minX + 6.0 * scale,
                centerY: baseRect.maxY - 6.0 * scale + CGFloat(sin(t * 3.8)) * 2.5 * scale * amp,
                size: 18.0 * scale
            )
            return [
                StardewVFXDrawLayer(asset: .highlightProud, rect: crownRect, alpha: 0.98, rotationRad: CGFloat(sin(t * 3.6)) * 0.05 * amp),
                StardewVFXDrawLayer(asset: .fxStarMote, rect: sparkRect, alpha: sparkAlpha, rotationRad: CGFloat(sin(t * 2.6)) * 0.12 * amp)
            ]

        case .done:
            let pulse = 1.0 + CGFloat(sin(t * 4.0)) * 0.06 * amp
            let bob = CGFloat(sin(t * 3.5)) * 2.6 * scale * amp
            let mainRect = clampedRect(centerX: emoteAnchorX, centerY: emoteAnchorY + bob, size: 30.0 * scale * pulse)
            let moteRect = clampedRect(
                centerX: baseRect.maxX - 8.0 * scale,
                centerY: baseRect.minY + baseRect.height * 0.56 + CGFloat(cos(t * 3.5)) * 2.2 * scale * amp,
                size: 17.0 * scale
            )
            return [
                StardewVFXDrawLayer(asset: .highlightDone, rect: mainRect, alpha: 0.96, rotationRad: CGFloat(sin(t * 2.8)) * 0.07 * amp),
                StardewVFXDrawLayer(asset: .fxStarMote, rect: moteRect, alpha: 0.85, rotationRad: CGFloat(-sin(t * 2.8)) * 0.10 * amp)
            ]

        case .zzz:
            let cycle = (t / 2.5).truncatingRemainder(dividingBy: 1.0)
            let driftY = CGFloat(cycle) * 7.5 * scale
            let driftX = CGFloat(sin(cycle * .pi * 2.0)) * 2.0 * scale * amp
            let alpha: CGFloat = cycle < 0.18 ? CGFloat(cycle / 0.18) : (cycle > 0.78 ? CGFloat((1.0 - cycle) / 0.22) : 0.96)
            let sz = (27.0 + CGFloat(cycle) * 5.0) * scale
            let anchorX = hasActivityBadge ? emoteAnchorX : (baseRect.maxX - baseRect.width * 0.18)
            let r = clampedRect(centerX: anchorX + driftX, centerY: baseRect.maxY - 2.0 * scale + driftY, size: sz)
            return [StardewVFXDrawLayer(asset: .sleepZzz, rect: r, alpha: max(0.25, alpha), rotationRad: 0.0)]

        case .doze:
            let cycle = (t / 3.0).truncatingRemainder(dividingBy: 1.0)
            let driftY = CGFloat(sin(cycle * .pi)) * 4.5 * scale * amp
            let alpha: CGFloat = 0.58 + 0.36 * CGFloat(sin(cycle * .pi))
            let sz = 27.0 * scale
            let anchorX = hasActivityBadge ? emoteAnchorX : (baseRect.maxX - baseRect.width * 0.18)
            let r = clampedRect(centerX: anchorX, centerY: baseRect.maxY - 1.0 * scale + driftY, size: sz)
            return [StardewVFXDrawLayer(asset: .sleepDoze, rect: r, alpha: alpha, rotationRad: CGFloat(sin(t * 1.2)) * 0.04 * amp)]

        case .walkDust:
            // Native dust PNGs (`dust_walk_1`, `dust_dash_1`, `dust_dash_2`) have the puff at left
            // and wispy speed tail drifting RIGHT:
            // - Moving LEFT (`isFacingLeft == true`): spawn at RIGHT heel (+1), drift RIGHT, `mirrored = false`.
            // - Moving RIGHT (`isFacingLeft == false`): spawn at LEFT heel (-1), drift LEFT, `mirrored = true`.
            let cycle = (t / 0.52).truncatingRemainder(dividingBy: 1.0)
            let trailSign: CGFloat = isFacingLeft ? 1.0 : -1.0
            let dustMirrored = !isFacingLeft
            let driftX = trailSign * (6.0 + CGFloat(cycle) * 7.0) * scale
            let driftY = CGFloat(cycle) * 4.0 * scale
            let sz = (19.0 + CGFloat(cycle) * 5.0) * scale
            let alpha = CGFloat(max(0.22, 1.0 - cycle * 0.75))
            let r = clampedRect(
                centerX: baseRect.midX + trailSign * baseRect.width * 0.26 + driftX,
                centerY: baseRect.minY + 7.0 * scale + driftY,
                size: sz
            )
            return [StardewVFXDrawLayer(asset: .dustWalk1, rect: r, alpha: alpha, rotationRad: 0.0, mirrored: dustMirrored)]

        case .dashDust:
            let cycle = (t / 0.40).truncatingRemainder(dividingBy: 1.0)
            let asset: StardewVFXAssetKey = cycle < 0.55 ? .dustDash1 : .dustDash2
            let trailSign: CGFloat = isFacingLeft ? 1.0 : -1.0
            let dustMirrored = !isFacingLeft
            let driftX = trailSign * (8.0 + CGFloat(cycle) * 10.0) * scale
            let driftY = CGFloat(cycle) * 5.0 * scale
            let sz = (25.0 + CGFloat(cycle) * 6.0) * scale
            let alpha = CGFloat(max(0.28, 1.0 - cycle * 0.65))
            let r = clampedRect(
                centerX: baseRect.midX + trailSign * baseRect.width * 0.28 + driftX,
                centerY: baseRect.minY + 9.0 * scale + driftY,
                size: sz
            )
            return [StardewVFXDrawLayer(asset: asset, rect: r, alpha: alpha, rotationRad: 0.0, mirrored: dustMirrored)]

        case .coding, .reading, .busy, .terminal, .scan, .compact:
            let bob = CGFloat(sin(t * 2.6)) * 2.2 * scale * amp
            let tilt: CGFloat = {
                switch kind {
                case .busy:
                    return CGFloat((t * 1.1).truncatingRemainder(dividingBy: .pi * 2.0))
                case .coding:
                    return CGFloat(sin(t * 4.8)) * 0.10 * amp
                case .scan:
                    return CGFloat(sin(t * 2.8)) * 0.12 * amp
                default:
                    return CGFloat(sin(t * 2.4)) * 0.04 * amp
                }
            }()
            let sz = 23.0 * scale
            let r = clampedRect(centerX: workFlankX, centerY: workFlankY + bob, size: sz)
            let alpha: CGFloat = 0.86 + 0.10 * CGFloat(sin(t * 2.6))
            return [StardewVFXDrawLayer(asset: frames[0], rect: r, alpha: alpha, rotationRad: tilt)]

        case .collabSend:
            let pulse = 1.0 + CGFloat(sin(t * 6.5)) * 0.12 * amp
            let x = isFacingLeft ? (baseRect.minX + 4.0 * scale) : (baseRect.maxX - 4.0 * scale)
            let y = baseRect.midY + 12.0 * scale + CGFloat(sin(t * 5.5)) * 2.5 * scale * amp
            let r = clampedRect(centerX: x, centerY: y, size: 22.0 * scale * pulse)
            return [StardewVFXDrawLayer(asset: .fxStarMote, rect: r, alpha: 0.94, rotationRad: CGFloat(sin(t * 4.0)) * 0.15 * amp)]

        case .collabReady:
            let pulse = 0.92 + CGFloat(abs(sin(t * 5.0))) * 0.14 * amp
            let r = clampedRect(centerX: emoteAnchorX, centerY: emoteAnchorY + CGFloat(sin(t * 4.2)) * 2.2 * scale * amp, size: 22.0 * scale * pulse)
            return [StardewVFXDrawLayer(asset: .fxStarMote, rect: r, alpha: 0.90, rotationRad: CGFloat(sin(t * 3.4)) * 0.10 * amp)]

        case .collabRecv:
            let phase = (t / 0.48).truncatingRemainder(dividingBy: 1.0)
            let burstAsset: StardewVFXAssetKey = phase < 0.5 ? .fxImpactBurst1 : .fxImpactBurst2
            let burstSize = (28.0 + CGFloat(phase) * 10.0) * scale
            let burstAlpha = CGFloat(max(0.35, 1.0 - phase * 0.55))
            let r = clampedRect(centerX: emoteAnchorX, centerY: emoteAnchorY, size: burstSize)
            return [StardewVFXDrawLayer(asset: burstAsset, rect: r, alpha: burstAlpha, rotationRad: CGFloat(phase * 0.30))]
        }
    }
}

/// Pure two-phase choreography math for cross-bot collaboration flight & 68% arrival burst.
public struct StardewInteractionTiming: Equatable, Sendable {
    /// Arrival progress threshold where the flying parcel hits the receiver and triggers impact starburst,
    /// cleanly bridging into the receiver's `reply` pose (`StageStateMachine.interactionReplyProgressThreshold = 0.66`).
    public static let arrivalProgress: Double = 0.68

    public let overallProgress: Double
    /// Normalized `0...1` flight travel along the arc (`0` at launch, `1` at `0.68` arrival).
    public let flightProgress: Double
    /// Normalized `0...1` launch burst intensity at sender.
    public let senderBurst: Double
    /// Normalized `0...1` impact starburst intensity at receiver (blooms around `0.68`).
    public let receiverBurst: Double
    /// Normalized `0...1` burst expansion progress for switching `fx_impact_burst_1` -> `fx_impact_burst_2`.
    public let receiverBurstPhase: Double
    /// Whether the flying hero parcel is still visibly traveling (or landing).
    public let parcelAlpha: Double

    public static func evaluate(overallProgress rawP: Double) -> StardewInteractionTiming {
        let p = min(max(rawP.isFinite ? rawP : 0.0, 0.0), 1.0)

        let launchStart = 0.06
        let flightSpan = arrivalProgress - launchStart // 0.62
        let flight = min(max((p - launchStart) / flightSpan, 0.0), 1.0)

        let senderBurst: Double = (p >= 0.04 && p <= 0.30)
            ? sin(((p - 0.04) / 0.26) * .pi)
            : 0.0

        let recvStart = 0.64
        let recvEnd = 0.96
        let receiverBurstPhase = min(max((p - recvStart) / (recvEnd - recvStart), 0.0), 1.0)
        let receiverBurst: Double = (p >= recvStart && p <= recvEnd)
            ? sin(receiverBurstPhase * .pi)
            : 0.0

        let parcelAlpha: Double = {
            if p < 0.06 { return p / 0.06 }
            if p <= arrivalProgress { return 1.0 }
            if p <= 0.78 { return max(0.0, 1.0 - (p - arrivalProgress) / 0.10) }
            return 0.0
        }()

        return StardewInteractionTiming(
            overallProgress: p,
            flightProgress: flight,
            senderBurst: senderBurst,
            receiverBurst: receiverBurst,
            receiverBurstPhase: receiverBurstPhase,
            parcelAlpha: parcelAlpha
        )
    }
}
