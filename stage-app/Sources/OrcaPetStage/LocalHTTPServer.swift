import Foundation
import Network
import OrcaPetStageCore

struct HTTPResponse {
    let statusCode: Int
    let statusText: String
    let body: Data

    static func from(_ routeResponse: StageRouteResponse) -> HTTPResponse {
        HTTPResponse(
            statusCode: routeResponse.statusCode,
            statusText: routeResponse.statusText,
            body: routeResponse.body
        )
    }

    static func json(_ object: Any, statusCode: Int = 200, statusText: String = "OK") -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return HTTPResponse(statusCode: statusCode, statusText: statusText, body: data)
    }

    static func error(_ message: String, statusCode: Int = 400, statusText: String = "Bad Request", extra: [String: Any] = [:]) -> HTTPResponse {
        var payload: [String: Any] = ["ok": false, "error": message]
        for (k, v) in extra {
            payload[k] = v
        }
        return json(payload, statusCode: statusCode, statusText: statusText)
    }
}

final class LocalHTTPServer {
    static let maxConcurrentConnections: Int = 32
    static let idleReadTimeoutSec: Int = 5

    let port: UInt16
    let authToken: String
    var requestHandler: ((ParsedHTTPRequest, @escaping (HTTPResponse) -> Void) -> Void)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.local.orca-pet-stage.http", qos: .utility)
    private var activeConnections: Int = 0

    init(port: UInt16, authToken: String) {
        self.port = port
        self.authToken = authToken
    }

    func start() throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "LocalHTTPServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(port)"])
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [port] state in
            switch state {
            case .ready:
                fputs("[OrcaPetStage] HTTP server listening on http://127.0.0.1:\(port)\n", stderr)
            case .failed(let err):
                fputs("[OrcaPetStage] HTTP listener failed: \(err)\n", stderr)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        if activeConnections >= Self.maxConcurrentConnections {
            connection.start(queue: queue)
            let resp = HTTPResponse.error("too_many_connections", statusCode: 503, statusText: "Service Unavailable")
            sendRawAndCancel(response: resp, on: connection)
            return
        }

        activeConnections += 1
        var released = false
        let releaseSlot = { [weak self] in
            guard !released else { return }
            released = true
            if let self, self.activeConnections > 0 {
                self.activeConnections -= 1
            }
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed:
                releaseSlot()
            default:
                break
            }
        }

        connection.start(queue: queue)
        receiveLoop(connection: connection, buffer: Data(), timeoutTimer: nil, releaseSlot: releaseSlot)
    }

    private func receiveLoop(
        connection: NWConnection,
        buffer: Data,
        timeoutTimer: DispatchSourceTimer?,
        releaseSlot: @escaping () -> Void
    ) {
        timeoutTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(Self.idleReadTimeoutSec))
        timer.setEventHandler {
            timer.cancel()
            connection.cancel()
            releaseSlot()
        }
        timer.resume()

        let maxWireBytes = HTTPRequestParser.maxHeaderBytes + HTTPRequestParser.maxBodyBytes + 16
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            timer.cancel()
            guard let self else {
                connection.cancel()
                releaseSlot()
                return
            }

            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }
            if accumulated.count > maxWireBytes {
                self.send(response: .error("payload_too_large", statusCode: 413, statusText: "Payload Too Large"), on: connection, releaseSlot: releaseSlot)
                return
            }

            switch HTTPRequestParser.parse(accumulated) {
            case .parsed(let parsed):
                if let secErr = HTTPSecurityGuard.validate(request: parsed, port: self.port, expectedToken: self.authToken) {
                    self.send(
                        response: .error(secErr.code, statusCode: secErr.statusCode, statusText: secErr.statusText),
                        on: connection,
                        releaseSlot: releaseSlot
                    )
                    return
                }
                self.dispatchRequest(parsed, on: connection, releaseSlot: releaseSlot)
                return

            case .error(let statusCode, let statusText, let code):
                self.send(
                    response: .error(code, statusCode: statusCode, statusText: statusText),
                    on: connection,
                    releaseSlot: releaseSlot
                )
                return

            case .incomplete:
                if isComplete || error != nil {
                    if !accumulated.isEmpty {
                        self.send(
                            response: .error("incomplete_request", statusCode: 400, statusText: "Bad Request"),
                            on: connection,
                            releaseSlot: releaseSlot
                        )
                    } else {
                        connection.cancel()
                        releaseSlot()
                    }
                    return
                }
                self.receiveLoop(connection: connection, buffer: accumulated, timeoutTimer: nil, releaseSlot: releaseSlot)
            }
        }
    }

    private func dispatchRequest(_ request: ParsedHTTPRequest, on connection: NWConnection, releaseSlot: @escaping () -> Void) {
        guard let handler = requestHandler else {
            send(response: .error("server_not_ready", statusCode: 503, statusText: "Service Unavailable"), on: connection, releaseSlot: releaseSlot)
            return
        }
        DispatchQueue.main.async {
            handler(request) { response in
                self.queue.async {
                    self.send(response: response, on: connection, releaseSlot: releaseSlot)
                }
            }
        }
    }

    private func send(response: HTTPResponse, on connection: NWConnection, releaseSlot: @escaping () -> Void) {
        var header = "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(response.body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "X-Content-Type-Options: nosniff\r\n"
        header += "X-Frame-Options: DENY\r\n"
        header += "Connection: close\r\n"
        header += "\r\n"

        var wire = Data(header.utf8)
        wire.append(response.body)

        connection.send(content: wire, completion: .contentProcessed { _ in
            connection.cancel()
            releaseSlot()
        })
    }

    private func sendRawAndCancel(response: HTTPResponse, on connection: NWConnection) {
        var header = "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(response.body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "X-Content-Type-Options: nosniff\r\n"
        header += "X-Frame-Options: DENY\r\n"
        header += "Connection: close\r\n"
        header += "\r\n"
        var wire = Data(header.utf8)
        wire.append(response.body)
        connection.send(content: wire, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
