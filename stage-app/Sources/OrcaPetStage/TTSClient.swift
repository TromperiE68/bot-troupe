import AVFoundation
import Foundation
import OrcaPetStageCore

/// Blocks HTTP redirects so loopback-validated TTS URLs cannot be redirected to internal/external targets (anti-SSRF).
private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Optional poller for an external TTS status JSON endpoint.
/// When `statusURL` is `nil` (the default), zero background timers or network requests run.
final class TTSClient {
    public private(set) var statusURL: URL?
    public private(set) var allowNonLoopback: Bool
    var onStatus: ((TTSStatusPayload?) -> Void)?

    private let session: URLSession
    private let delegate = NoRedirectSessionDelegate()
    private var timer: DispatchSourceTimer?
    private var backoffPolicy = TTSPollBackoffPolicy()
    private var currentIntervalMs: Int = TTSPollBackoffPolicy.idleIntervalMs
    private var isStarted: Bool = false
    private var isFastPolling: Bool = false
    private var fastPollGraceUntil: Double = 0.0
    private var inFlight: Bool = false

    var isConfigured: Bool {
        statusURL != nil
    }

    init(statusURLString: String? = nil, allowNonLoopback: Bool = false) {
        self.allowNonLoopback = allowNonLoopback
        self.statusURL = Self.parseURL(statusURLString, allowNonLoopback: allowNonLoopback)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.9
        cfg.timeoutIntervalForResource = 1.2
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        timer?.cancel()
        session.invalidateAndCancel()
    }

    func start() {
        isStarted = true
        guard statusURL != nil else { return }
        backoffPolicy.reset()
        isFastPolling = false
        reschedule(intervalMs: effectiveIntervalMs())
        pollOnce()
    }

    func stop() {
        isStarted = false
        timer?.cancel()
        timer = nil
        backoffPolicy.reset()
        isFastPolling = false
        currentIntervalMs = TTSPollBackoffPolicy.idleIntervalMs
        session.invalidateAndCancel()
    }

    func updateStatusURL(_ raw: String?, allowNonLoopback: Bool) {
        self.allowNonLoopback = allowNonLoopback
        let next = Self.parseURL(raw, allowNonLoopback: allowNonLoopback)
        guard next != statusURL else { return }
        statusURL = next
        backoffPolicy.reset()
        isFastPolling = false
        if next == nil {
            timer?.cancel()
            timer = nil
            fastPollGraceUntil = 0.0
            currentIntervalMs = TTSPollBackoffPolicy.idleIntervalMs
            onStatus?(nil)
        } else if isStarted {
            reschedule(intervalMs: effectiveIntervalMs())
            pollOnce()
        }
    }

    /// Briefly boost polling cadence when a bot just finished or clicked to speak, then drop back to 850ms idle polling.
    /// Explicitly resets offline backoff so user-triggered speech promptly re-checks `/status`.
    func boostPolling(forSeconds duration: Double = 8.0) {
        guard statusURL != nil else { return }
        let now = Date().timeIntervalSince1970
        fastPollGraceUntil = max(fastPollGraceUntil, now + duration)
        backoffPolicy.reset()
        updateCadence()
    }

    /// Explicitly resets offline backoff and restores the normal polling interval.
    func resetBackoff(pollImmediately: Bool = false) {
        backoffPolicy.reset()
        guard isStarted, statusURL != nil else { return }
        updateCadence()
        if pollImmediately {
            pollOnce()
        }
    }

    /// Fast-polls while TTS is actively playing/synthesizing (or within brief boost window); idles at 850ms (< 1s) otherwise.
    /// Does not reset offline backoff so repeated runtime sync calls cannot cause high-frequency GETs against an unreachable server.
    func setActivePlayback(_ playing: Bool) {
        isFastPolling = playing
        updateCadence()
    }

    private func effectiveIntervalMs() -> Int {
        let now = Date().timeIntervalSince1970
        return backoffPolicy.intervalMs(isFastPolling: isFastPolling || now < fastPollGraceUntil)
    }

    private func updateCadence() {
        guard isStarted, statusURL != nil else { return }
        let desired = effectiveIntervalMs()
        if desired != currentIntervalMs {
            reschedule(intervalMs: desired)
        }
    }

    func pollOnce() {
        guard let url = statusURL, !inFlight else { return }
        inFlight = true
        let allowRemote = allowNonLoopback
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let task = session.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            let parsed: TTSStatusPayload?
            if error == nil,
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               TTSResponseSafety.isAllowedFinalURL(http.url, expectedURL: url, allowNonLoopback: allowRemote),
               let data,
               data.count <= TTSResponseSafety.maxStatusResponseBytes {
                parsed = try? JSONDecoder().decode(TTSStatusPayload.self, from: data)
            } else {
                parsed = nil
            }
            DispatchQueue.main.async {
                self.inFlight = false
                if parsed != nil {
                    self.backoffPolicy.reset()
                } else {
                    self.backoffPolicy.recordFailure()
                }
                let active = (parsed?.playing ?? false) || (parsed?.synthesizing ?? false)
                self.isFastPolling = active
                self.updateCadence()
                self.onStatus?(parsed)
            }
        }
        task.resume()
    }

    private func reschedule(intervalMs: Int) {
        currentIntervalMs = intervalMs
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        let leewayMs = intervalMs >= 2_000 ? 200 : (intervalMs >= 800 ? 80 : 50)
        t.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(leewayMs)
        )
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        t.resume()
        timer = t
    }

    static func parseURL(_ raw: String?, allowNonLoopback: Bool = false) -> URL? {
        guard let raw else { return nil }
        guard case .success(let url) = TTSCommandValidator.validateURL(raw, allowNonLoopback: allowNonLoopback) else {
            return nil
        }
        return url
    }
}

/// Abstraction for native macOS system voice playback so tests and previews never speak aloud.
protocol SystemSpeechSpeaking: AnyObject {
    @discardableResult
    func speak(text: String, language: StageLanguage, completion: ((Bool) -> Void)?) -> Bool
    func stop()
}

/// Lazy macOS `AVSpeechSynthesizer` wrapper (zero third-party deps, zero audio work until first `.system` speak).
final class AVSystemSpeechSpeaker: NSObject, SystemSpeechSpeaking, AVSpeechSynthesizerDelegate {
    private var synthesizer: AVSpeechSynthesizer?
    private var activeCompletion: ((Bool) -> Void)?

    @discardableResult
    func speak(text: String, language: StageLanguage, completion: ((Bool) -> Void)?) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            completion?(false)
            return false
        }
        let synth: AVSpeechSynthesizer
        if let existing = synthesizer {
            synth = existing
        } else {
            let created = AVSpeechSynthesizer()
            created.delegate = self
            synthesizer = created
            synth = created
        }

        if synth.isSpeaking {
            activeCompletion = nil
            synth.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: clean)
        let localeTag = (language == .zh) ? "zh-CN" : "en-US"
        utterance.voice = AVSpeechSynthesisVoice(language: localeTag)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        activeCompletion = completion
        synth.speak(utterance)
        return true
    }

    deinit {
        synthesizer?.delegate = nil
        synthesizer?.stopSpeaking(at: .immediate)
    }

    func stop() {
        activeCompletion = nil
        synthesizer?.delegate = nil
        synthesizer?.stopSpeaking(at: .immediate)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let done = activeCompletion
        activeCompletion = nil
        DispatchQueue.main.async { done?(true) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let done = activeCompletion
        activeCompletion = nil
        DispatchQueue.main.async { done?(false) }
    }
}

/// Optional generic speech dispatcher for explicit user pet interactions.
/// Supports off, macOS `AVSpeechSynthesizer` system voice, loopback HTTP JSON POST (`ttsSpeakUrl`),
/// or a strictly validated, locally user-confirmed argv-only command template (`ttsSpeakCommand`).
/// Untrusted events can never execute custom commands.
final class TTSSpeaker {
    typealias CommandExecutor = (ValidatedTTSCommand, String, String, String, String) -> Bool

    private let session: URLSession
    private let delegate = NoRedirectSessionDelegate()
    private let commandQueue = DispatchQueue(label: "com.local.orca-pet-stage.tts-speaker", qos: .utility)
    private let systemSpeaker: SystemSpeechSpeaking
    private let commandExecutor: CommandExecutor

    private let lock = NSLock()
    private var voiceMode: VoiceMode
    private var speakURL: URL?
    private var allowNonLoopback: Bool
    private var validatedCommand: ValidatedTTSCommand?
    private var commandConfirmedByUser: Bool
    private var trustValidator: ((String) -> Bool)?

    var isConfigured: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isConfiguredLocked()
    }

    private func isConfiguredLocked() -> Bool {
        switch voiceMode {
        case .off:
            return false
        case .system:
            return true
        case .custom:
            if speakURL != nil {
                return true
            }
            return TTSCommandAuthorization.canExecute(
                command: validatedCommand,
                invocationSource: .userClick,
                trustValidator: trustValidator,
                legacyStaticConfirmed: commandConfirmedByUser
            )
        }
    }

    init(
        speakURLString: String? = nil,
        speakCommand: String? = nil,
        allowNonLoopback: Bool = false,
        voiceMode: VoiceMode? = nil,
        commandConfirmedByUser: Bool = false,
        trustValidator: ((String) -> Bool)? = nil,
        systemSpeaker: SystemSpeechSpeaking? = nil,
        commandExecutor: CommandExecutor? = nil
    ) {
        self.allowNonLoopback = allowNonLoopback
        self.speakURL = TTSClient.parseURL(speakURLString, allowNonLoopback: allowNonLoopback)
        self.validatedCommand = Self.validateCommandTemplate(speakCommand)
        self.commandConfirmedByUser = commandConfirmedByUser
        self.trustValidator = trustValidator
        if let voiceMode {
            self.voiceMode = voiceMode
        } else if self.speakURL != nil || self.validatedCommand != nil {
            self.voiceMode = .custom
        } else {
            self.voiceMode = .off
        }
        self.systemSpeaker = systemSpeaker ?? AVSystemSpeechSpeaker()
        self.commandExecutor = commandExecutor ?? Self.runValidatedCommand

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.0
        cfg.timeoutIntervalForResource = 3.0
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    func update(
        speakURLString: String?,
        speakCommand: String?,
        allowNonLoopback: Bool = false,
        voiceMode: VoiceMode? = nil,
        commandConfirmedByUser: Bool = false,
        trustValidator: ((String) -> Bool)? = nil
    ) {
        lock.lock()
        self.allowNonLoopback = allowNonLoopback
        self.speakURL = TTSClient.parseURL(speakURLString, allowNonLoopback: allowNonLoopback)
        self.validatedCommand = Self.validateCommandTemplate(speakCommand)
        self.commandConfirmedByUser = commandConfirmedByUser
        if let trustValidator {
            self.trustValidator = trustValidator
        }
        if let voiceMode {
            self.voiceMode = voiceMode
        } else if self.speakURL != nil || self.validatedCommand != nil {
            self.voiceMode = .custom
        } else {
            self.voiceMode = .off
        }
        lock.unlock()
    }

    func setTrustValidator(_ validator: ((String) -> Bool)?) {
        lock.lock()
        self.trustValidator = validator
        lock.unlock()
    }

    deinit {
        systemSpeaker.stop()
        session.invalidateAndCancel()
    }

    func stop() {
        systemSpeaker.stop()
        session.invalidateAndCancel()
    }

    /// Dispatches a non-blocking speech request if configured. Returns `true` if a request was dispatched.
    /// Untrusted events can never execute custom commands, and trust is re-verified immediately before execution.
    @discardableResult
    func speak(
        botId: String,
        text: String,
        language: StageLanguage,
        emotion: String = "neutral",
        invocationSource: TTSSpeechInvocationSource = .userClick,
        completion: ((Bool) -> Void)? = nil
    ) -> Bool {
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else {
            completion?(false)
            return false
        }

        lock.lock()
        let activeMode = voiceMode
        let activeURL = speakURL
        let allowRemote = allowNonLoopback
        let candidateCommand = validatedCommand
        let staticFlag = commandConfirmedByUser
        let validator = trustValidator
        lock.unlock()

        switch activeMode {
        case .off:
            completion?(false)
            return false

        case .system:
            return systemSpeaker.speak(text: cleanText, language: language, completion: completion)

        case .custom:
            if let url = activeURL {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                let payload: [String: Any] = [
                    "text": cleanText,
                    "bot": botId,
                    "emotion": emotion,
                    "lang": language.rawValue,
                    "source": invocationSource.rawValue,
                    "chunk": false
                ]
                guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
                    completion?(false)
                    return false
                }
                req.httpBody = body
                let task = session.dataTask(with: req) { _, response, error in
                    let ok = (error == nil)
                        && ((response as? HTTPURLResponse).map {
                            (200..<300).contains($0.statusCode)
                                && TTSResponseSafety.isAllowedFinalURL($0.url, expectedURL: url, allowNonLoopback: allowRemote)
                        } ?? false)
                    if let completion {
                        DispatchQueue.main.async { completion(ok) }
                    }
                }
                task.resume()
                return true
            }

            // Fail closed: dynamic validator always wins over legacy static flag, and untrusted events are rejected.
            guard TTSCommandAuthorization.canExecute(
                command: candidateCommand,
                invocationSource: invocationSource,
                trustValidator: validator,
                legacyStaticConfirmed: staticFlag
            ), let command = candidateCommand else {
                completion?(false)
                return false
            }

            let executor = commandExecutor
            commandQueue.async { [weak self] in
                guard let self else {
                    if let completion {
                        DispatchQueue.main.async { completion(false) }
                    }
                    return
                }
                // Re-verify live mode, active command identity, and dynamic trust immediately prior to execution.
                self.lock.lock()
                let stillCustom = (self.voiceMode == .custom)
                let stillNoURL = (self.speakURL == nil)
                let currentCommand = self.validatedCommand
                let currentStaticFlag = self.commandConfirmedByUser
                let currentValidator = self.trustValidator
                self.lock.unlock()

                guard stillCustom,
                      stillNoURL,
                      currentCommand?.rawTemplate == command.rawTemplate,
                      TTSCommandAuthorization.canExecute(
                        command: currentCommand,
                        invocationSource: invocationSource,
                        trustValidator: currentValidator,
                        legacyStaticConfirmed: currentStaticFlag
                      ) else {
                    if let completion {
                        DispatchQueue.main.async { completion(false) }
                    }
                    return
                }

                let ok = executor(command, botId, cleanText, language.rawValue, emotion)
                if let completion {
                    DispatchQueue.main.async { completion(ok) }
                }
            }
            return true
        }
    }

    private static func validateCommandTemplate(_ raw: String?) -> ValidatedTTSCommand? {
        guard let raw else { return nil }
        guard case .success(let validated) = TTSCommandValidator.validateCommand(raw) else {
            return nil
        }
        return validated
    }

    /// Executes a validated command directly as `executableURL` + argv without invoking a shell or `/usr/bin/env`.
    private static func runValidatedCommand(
        _ command: ValidatedTTSCommand,
        botId: String,
        text: String,
        language: String,
        emotion: String
    ) -> Bool {
        guard let execURL = TTSCommandValidator.resolveExecutableURL(for: command.executableToken) else {
            return false
        }
        let args = command.buildArguments(
            botId: botId,
            text: text,
            language: language,
            emotion: emotion
        )
        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["ORCA_PET_BOT"] = botId
        env["ORCA_PET_TEXT"] = text
        env["ORCA_PET_LANG"] = language
        env["ORCA_PET_EMOTION"] = emotion
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }
}
