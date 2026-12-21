import AppKit
import Foundation
import OrcaPetStageCore

/// Procedural alert sound cues synthesized purely in memory (zero bundled audio assets).
public enum AlertSoundKind: String, Sendable {
    case asking
    case done

    fileprivate var coreCue: AlertCueKind {
        switch self {
        case .asking: return .asking
        case .done: return .done
        }
    }
}

/// Abstraction over audio playback so unit tests and previews never trigger real hardware audio.
public protocol AlertSoundBackend: AnyObject {
    var isPlaying: Bool { get }
    func play(wavData: Data, onFinish: @escaping @Sendable (Bool) -> Void) -> Bool
    func stop()
}

/// Production AppKit backend backed by `NSSound`.
public final class NSSoundAlertBackend: NSObject, AlertSoundBackend, NSSoundDelegate {
    private var cachedSounds: [Data: NSSound] = [:]
    private var activeSound: NSSound?
    private var finishHandler: (@Sendable (Bool) -> Void)?

    public var isPlaying: Bool {
        activeSound?.isPlaying == true
    }

    public func play(wavData: Data, onFinish: @escaping @Sendable (Bool) -> Void) -> Bool {
        let sound: NSSound
        if let existing = cachedSounds[wavData] {
            sound = existing
        } else if let created = NSSound(data: wavData) {
            cachedSounds[wavData] = created
            sound = created
        } else {
            return false
        }

        if let active = activeSound {
            finishHandler = nil
            active.stop()
            activeSound = nil
        }

        sound.currentTime = 0.0
        sound.delegate = self
        finishHandler = onFinish
        guard sound.play() else {
            finishHandler = nil
            return false
        }
        activeSound = sound
        return true
    }

    deinit {
        activeSound?.delegate = nil
        activeSound?.stop()
        for sound in cachedSounds.values {
            sound.delegate = nil
        }
    }

    public func stop() {
        finishHandler = nil
        activeSound?.delegate = nil
        activeSound?.stop()
        activeSound = nil
    }

    public func sound(_ sound: NSSound, didFinishPlaying finished: Bool) {
        guard activeSound === sound else { return }
        let handler = finishHandler
        finishHandler = nil
        activeSound = nil
        handler?(finished)
    }
}

/// Zero-dependency 44.1kHz / 16-bit mono PCM WAV synthesizer and single-channel alert player.
/// Waveform parameters adapted from the MIT-licensed synthesizer in `lokicorvus/crosspet`.
public final class AlertSoundPlayer: NSObject, NSSoundDelegate {
    private static let sampleRate: Double = 44_100.0
    private static let throttleIntervalSec: TimeInterval = 1.0
    private static let maxDedupeEntries: Int = 128

    private let gate: AlertSoundGate
    private let backend: AlertSoundBackend
    private var cachedWAVData: [AlertSoundKind: Data] = [:]
    private var cachedSounds: [AlertSoundKind: NSSound] = [:]
    private var currentSound: NSSound?

    public override init() {
        self.gate = AlertSoundGate(
            throttleIntervalSec: Self.throttleIntervalSec,
            maxDedupeEntries: Self.maxDedupeEntries
        )
        self.backend = NSSoundAlertBackend()
        super.init()
    }

    /// Designated initializer allowing tests and offscreen tools to inject a silent backend double.
    public init(backend: AlertSoundBackend, gate: AlertSoundGate = AlertSoundGate()) {
        self.gate = gate
        self.backend = backend
        super.init()
    }

    @discardableResult
    public func play(kind: AlertSoundKind, dedupeKey: String, now: Date = Date()) -> Bool {
        if !backend.isPlaying && currentSound?.isPlaying != true && gate.activeCue != nil {
            gate.markStopped()
        }
        guard gate.canPlay(cue: kind.coreCue, dedupeKey: dedupeKey, now: now) else {
            return false
        }

        let wavData = cachedWAVData[kind] ?? Self.makeWAVData(for: kind)
        cachedWAVData[kind] = wavData

        if backend.isPlaying {
            backend.stop()
            gate.markStopped()
        }

        let started = backend.play(wavData: wavData) { [weak self] _ in
            self?.gate.markStopped()
        }
        guard started else {
            return false
        }

        gate.recordStarted(cue: kind.coreCue, dedupeKey: dedupeKey, now: now)
        return true
    }

    public func stop() {
        backend.stop()
        currentSound?.stop()
        currentSound = nil
        gate.markStopped()
    }

    public func sound(_ sound: NSSound, didFinishPlaying finished: Bool) {
        if currentSound === sound {
            currentSound = nil
            gate.markStopped()
        }
    }

    /// Generates a 44.1kHz, 16-bit signed little-endian mono PCM WAV in memory.
    public static func makeWAVData(for kind: AlertSoundKind) -> Data {
        switch kind {
        case .asking:
            return renderWAV(seconds: 0.55, peak: 0.198, adaptiveFade: true) { mixer in
                for start in [0.0, 0.094] {
                    mixer.tap(start: start, freq: 468.0, gain: 0.46)
                    mixer.note(start: start, midi: 74.0, gain: 0.70, decay: 0.029, glass: 0.055)
                }
                mixer.glide(start: 0.222, duration: 0.138, fromHz: 675.0, toHz: 886.0, gain: 0.60)
                mixer.note(start: 0.316, midi: 81.0, gain: 0.68, decay: 0.049, glass: 0.050)
            }
        case .done:
            return renderWAV(seconds: 0.79, peak: 0.195, adaptiveFade: false) { mixer in
                mixer.note(start: 0.0, midi: 71.0, gain: 0.78, decay: 0.109, glass: 0.075)
                mixer.note(start: 0.128, midi: 76.0, gain: 0.91, decay: 0.137, glass: 0.080)
                mixer.note(start: 0.131, midi: 64.0, gain: 0.19, decay: 0.094, glass: 0.040)
            }
        }
    }

    private struct PCMMixer {
        let rate: Double
        let adaptiveFade: Bool
        var samples: [Double]

        init(seconds: Double, rate: Double, adaptiveFade: Bool) {
            self.rate = rate
            self.adaptiveFade = adaptiveFade
            self.samples = Array(repeating: 0.0, count: Int((seconds * rate).rounded()))
        }

        private mutating func mix(start: Double, duration: Double, generator: (Double, Double) -> Double) {
            let at = Int((start * rate).rounded())
            guard at < samples.count else { return }
            let length = min(samples.count - at, Int((duration * rate).rounded()))
            guard length > 0 else { return }

            let fadeSamples = adaptiveFade
                ? min(rate * 0.025, Double(length) * 0.25)
                : (rate * 0.025)
            let denom = max(1.0, fadeSamples)

            for i in 0..<length {
                let fade = min(1.0, Double(length - 1 - i) / denom)
                let t = Double(i) / rate
                let u = Double(i) / Double(length)
                samples[at + i] += generator(t, u) * fade
            }
        }

        /// Soft mallet-bar harmonic tone with gentle body detune and fast upper partial decay.
        mutating func note(start: Double, midi: Double, gain: Double, decay: Double = 0.145, glass: Double = 0.16) {
            let freq = 440.0 * pow(2.0, (midi - 69.0) / 12.0)
            let omega = 2.0 * .pi * freq
            mix(start: start, duration: decay * 6.0) { t, _ in
                let p = omega * t
                let env = exp(-t / decay)
                let attack = 1.0 - exp(-t / 0.0038)
                let body = 0.77 * sin(p)
                    + 0.17 * sin(p * 1.003)
                    + 0.18 * env * sin(2.003 * p)
                    + glass * env * env * sin(p * 3.98)
                    + 0.11 * exp(-t * 70.0) * sin(p * 2.76)
                return gain * attack * env * body
            }
        }

        /// Crisp short percussive tap.
        mutating func tap(start: Double, freq: Double, gain: Double) {
            mix(start: start, duration: 0.085) { t, _ in
                let env = exp(-t * 68.0) * (1.0 - exp(-t * 2600.0))
                let phase = 2.0 * .pi * (freq * t + 1.1 * (1.0 - exp(-t * 130.0)))
                return gain * env * (sin(phase) + 0.24 * sin(2.0 * .pi * freq * 2.34 * t))
            }
        }

        /// Phase-continuous pitch glide for gentle questioning inflection.
        mutating func glide(start: Double, duration: Double, fromHz: Double, toHz: Double, gain: Double) {
            mix(start: start, duration: duration) { t, u in
                let p = 2.0 * .pi * t * (fromHz + (toHz - fromHz) * u * 0.5)
                let env = pow(sin(.pi * u), 1.5)
                return gain * env * (sin(p) + 0.12 * sin(2.0 * p))
            }
        }
    }

    private static func renderWAV(
        seconds: Double,
        peak: Double,
        adaptiveFade: Bool,
        compose: (inout PCMMixer) -> Void
    ) -> Data {
        var mixer = PCMMixer(seconds: seconds, rate: sampleRate, adaptiveFade: adaptiveFade)
        compose(&mixer)

        // Two short room reflections so cues feel warm instead of overly dry on headphones.
        let reflections: [(ms: Double, weight: Double)] = [(27.0, 0.07), (43.0, 0.035)]
        for reflection in reflections {
            let lag = Int((sampleRate * reflection.ms / 1000.0).rounded())
            guard lag > 0, lag < mixer.samples.count else { continue }
            for i in stride(from: mixer.samples.count - 1, through: lag, by: -1) {
                mixer.samples[i] += mixer.samples[i - lag] * reflection.weight
            }
        }

        var maxAmp = 0.0
        for sample in mixer.samples {
            maxAmp = max(maxAmp, abs(sample))
        }
        let normScale = maxAmp > 1e-9 ? (peak / maxAmp) : 0.0

        let sampleCount = mixer.samples.count
        let pcmByteCount = sampleCount * 2
        var data = Data()
        data.reserveCapacity(44 + pcmByteCount)

        func appendASCII(_ text: String) {
            data.append(contentsOf: text.utf8)
        }
        func appendUInt32LE(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt16LE(_ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendInt16LE(_ value: Int16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        let rateU32 = UInt32(sampleRate)
        appendASCII("RIFF")
        appendUInt32LE(UInt32(36 + pcmByteCount))
        appendASCII("WAVEfmt ")
        appendUInt32LE(16) // PCM fmt chunk size
        appendUInt16LE(1)  // PCM format
        appendUInt16LE(1)  // Mono
        appendUInt32LE(rateU32)
        appendUInt32LE(rateU32 * 2) // Byte rate (sampleRate * channels * 2)
        appendUInt16LE(2)  // Block align
        appendUInt16LE(16) // Bits per sample
        appendASCII("data")
        appendUInt32LE(UInt32(pcmByteCount))

        let tailEdgeDenom = 882.0 // ~20ms soft fade-out at buffer end
        let headEdgeDenom = 18.0
        for (idx, sample) in mixer.samples.enumerated() {
            let edge = min(1.0, min(Double(idx) / headEdgeDenom, Double(sampleCount - 1 - idx) / tailEdgeDenom))
            let scaled = (sample * normScale * edge * 32_767.0).rounded()
            let clamped = max(Double(Int16.min), min(Double(Int16.max), scaled))
            appendInt16LE(Int16(clamped))
        }

        return data
    }
}
