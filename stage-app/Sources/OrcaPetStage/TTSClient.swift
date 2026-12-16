import Foundation
import OrcaPetStageCore

/// Optional poller for an external TTS status JSON endpoint.
/// When `statusURL` is `nil` (the default), zero background timers or network requests run.
final class TTSClient {
    public private(set) var statusURL: URL?
    var onStatus: ((TTSStatusPayload?) -> Void)?

    private let session: URLSession
    private var timer: DispatchSourceTimer?
    private var currentIntervalMs: Int = 1500
    private var isStarted: Bool = false
    private var isActivePolling: Bool = false
    private var inFlight: Bool = false

    var isConfigured: Bool {
        statusURL != nil
    }

    init(statusURLString: String? = nil) {
        self.statusURL = Self.parseURL(statusURLString)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.9
        cfg.timeoutIntervalForResource = 1.2
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    func start() {
        isStarted = true
        guard statusURL != nil else { return }
        reschedule(intervalMs: isActivePolling ? 380 : 1500)
        pollOnce()
    }

    func stop() {
        isStarted = false
        timer?.cancel()
        timer = nil
        session.invalidateAndCancel()
    }

    func updateStatusURL(_ raw: String?) {
        let next = Self.parseURL(raw)
        guard next != statusURL else { return }
        statusURL = next
        if next == nil {
            timer?.cancel()
            timer = nil
            onStatus?(nil)
        } else if isStarted {
            reschedule(intervalMs: isActivePolling ? 380 : 1500)
            pollOnce()
        }
    }

    func setActivePolling(_ active: Bool) {
        isActivePolling = active
        guard isStarted, statusURL != nil else { return }
        let desired = active ? 380 : 1500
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
            leeway: .milliseconds(50)
        )
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        t.resume()
        timer = t
    }

    private static func parseURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }
}
