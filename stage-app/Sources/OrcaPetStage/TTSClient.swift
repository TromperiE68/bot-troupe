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
    private var currentIntervalMs: Int = 1500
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

    func start() {
        isStarted = true
        guard statusURL != nil else { return }
        reschedule(intervalMs: effectiveIntervalMs())
        pollOnce()
    }

    func stop() {
        isStarted = false
        timer?.cancel()
        timer = nil
        session.invalidateAndCancel()
    }

    func updateStatusURL(_ raw: String?, allowNonLoopback: Bool) {
        self.allowNonLoopback = allowNonLoopback
        let next = Self.parseURL(raw, allowNonLoopback: allowNonLoopback)
        guard next != statusURL else { return }
        statusURL = next
        if next == nil {
            timer?.cancel()
            timer = nil
            onStatus?(nil)
        } else if isStarted {
            reschedule(intervalMs: effectiveIntervalMs())
            pollOnce()
        }
    }

    /// Briefly boost polling cadence when a bot just finished or clicked to speak, then drop back to 1500ms idle polling.
    func boostPolling(forSeconds duration: Double = 8.0) {
        let now = Date().timeIntervalSince1970
        fastPollGraceUntil = max(fastPollGraceUntil, now + duration)
        updateCadence()
    }

    /// Fast-polls only while TTS is actively playing/synthesizing (or within brief boost window); idles at 1500ms otherwise.
    func setActivePlayback(_ playing: Bool) {
        isFastPolling = playing
        updateCadence()
    }

    private func effectiveIntervalMs() -> Int {
        let now = Date().timeIntervalSince1970
        if isFastPolling || now < fastPollGraceUntil {
            return 450
        }
        return 1500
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
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let task = session.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            let parsed: TTSStatusPayload?
            if error == nil,
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let data {
                parsed = try? JSONDecoder().decode(TTSStatusPayload.self, from: data)
            } else {
                parsed = nil
            }
            DispatchQueue.main.async {
                self.inFlight = false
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
        t.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(intervalMs >= 1500 ? 120 : 50)
        )
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        t.resume()
        timer = t
    }

    static func parseURL(_ raw: String?, allowNonLoopback: Bool = false) -> URL? {
        LoopbackURLValidator.validateTTSURL(raw, allowNonLoopback: allowNonLoopback)
    }
}

/// Optional generic speech dispatcher for pet click interactions.
/// Supports HTTP JSON POST (`ttsSpeakUrl`, e.g. local TTS queue `/enqueue`) or an optional CLI command template (`ttsSpeakCommand`).
/// When neither is configured, gracefully degrades to silent visual feedback with zero network or process overhead.
final class TTSSpeaker {
    private let session: URLSession
    private let delegate = NoRedirectSessionDelegate()
    private let commandQueue = DispatchQueue(label: "com.local.orca-pet-stage.tts-speaker", qos: .utility)
    private var speakURL: URL?
    private var speakCommand: String?

    var isConfigured: Bool {
        speakURL != nil || speakCommand != nil
    }

    init(speakURLString: String? = nil, speakCommand: String? = nil, allowNonLoopback: Bool = false) {
        self.speakURL = TTSClient.parseURL(speakURLString, allowNonLoopback: allowNonLoopback)
        self.speakCommand = Self.cleanCommand(speakCommand)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.0
        cfg.timeoutIntervalForResource = 3.0
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    func update(speakURLString: String?, speakCommand: String?, allowNonLoopback: Bool = false) {
        self.speakURL = TTSClient.parseURL(speakURLString, allowNonLoopback: allowNonLoopback)
        self.speakCommand = Self.cleanCommand(speakCommand)
    }

    func stop() {
        session.invalidateAndCancel()
    }

    /// Dispatches a non-blocking speech request if configured. Returns `true` if a request was dispatched.
    @discardableResult
    func speak(
        botId: String,
        text: String,
        language: StageLanguage,
        emotion: String = "neutral",
        completion: ((Bool) -> Void)? = nil
    ) -> Bool {
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else {
            completion?(false)
            return false
        }

        if let url = speakURL {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let payload: [String: Any] = [
                "text": cleanText,
                "bot": botId,
                "emotion": emotion,
                "lang": language.rawValue,
                "source": "pet-click",
                "chunk": false
            ]
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
                completion?(false)
                return false
            }
            req.httpBody = body
            let task = session.dataTask(with: req) { _, response, error in
                let ok = (error == nil) && ((response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false)
                if let completion {
                    DispatchQueue.main.async { completion(ok) }
                }
            }
            task.resume()
            return true
        }

        if let commandTemplate = speakCommand {
            commandQueue.async {
                let ok = Self.runCommandTemplate(
                    commandTemplate,
                    botId: botId,
                    text: cleanText,
                    language: language.rawValue,
                    emotion: emotion
                )
                if let completion {
                    DispatchQueue.main.async { completion(ok) }
                }
            }
            return true
        }

        completion?(false)
        return false
    }

    private static func cleanCommand(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func runCommandTemplate(
        _ template: String,
        botId: String,
        text: String,
        language: String,
        emotion: String
    ) -> Bool {
        // Tokenize template without invoking a shell to avoid command injection
        let tokens = template.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let executable = tokens.first, !executable.isEmpty else { return false }
        let expandedExec = (executable as NSString).expandingTildeInPath
        let args = tokens.dropFirst().map { tok in
            tok
                .replacingOccurrences(of: "{bot}", with: botId)
                .replacingOccurrences(of: "{text}", with: text)
                .replacingOccurrences(of: "{lang}", with: language)
                .replacingOccurrences(of: "{emotion}", with: emotion)
        }

        let proc = Process()
        if expandedExec.hasPrefix("/") {
            proc.executableURL = URL(fileURLWithPath: expandedExec)
            proc.arguments = args
        } else {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = [expandedExec] + args
        }
        var env = ProcessInfo.processInfo.environment
        env["ORCA_PET_BOT"] = botId
        env["ORCA_PET_TEXT"] = text
        env["ORCA_PET_LANG"] = language
        env["ORCA_PET_EMOTION"] = emotion
        proc.environment = env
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
