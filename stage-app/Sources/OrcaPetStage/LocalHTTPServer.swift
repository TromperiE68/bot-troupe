import Foundation
import Network

struct HTTPRequest {
    let method: String
    let path: String
    let body: Data
}

struct HTTPResponse {
    let statusCode: Int
    let statusText: String
    let body: Data

    static func json(_ object: Any, statusCode: Int = 200, statusText: String = "OK") -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return HTTPResponse(statusCode: statusCode, statusText: statusText, body: data)
    }

    static func error(_ message: String, statusCode: Int = 400, statusText: String = "Bad Request") -> HTTPResponse {
        json(["ok": false, "error": message], statusCode: statusCode, statusText: statusText)
    }
}

final class LocalHTTPServer {
    let port: UInt16
    var requestHandler: ((HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.local.orca-pet-stage.http", qos: .utility)

    init(port: UInt16) {
        self.port = port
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
        connection.start(queue: queue)
        receiveLoop(connection: connection, buffer: Data())
    }

    private func receiveLoop(connection: NWConnection, buffer: Data) {
        let maxRequestSize = 256 * 1024
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }
            if accumulated.count > maxRequestSize {
                self.send(response: .error("payload_too_large", statusCode: 413, statusText: "Payload Too Large"), on: connection)
                return
            }

            if let parsed = self.tryParseHTTPRequest(accumulated) {
                self.dispatchRequest(parsed, on: connection)
                return
            }

            if isComplete || error != nil {
                if !accumulated.isEmpty, let parsed = self.tryParseHTTPRequest(accumulated, allowPartialBody: true) {
                    self.dispatchRequest(parsed, on: connection)
                } else {
                    connection.cancel()
                }
                return
            }

            self.receiveLoop(connection: connection, buffer: accumulated)
        }
    }

    private func tryParseHTTPRequest(_ data: Data, allowPartialBody: Bool = false) -> HTTPRequest? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: delimiter) else { return nil }

        let headerData = data[..<range.lowerBound]
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var contentLength = 0
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "content-length" {
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    contentLength = Int(val) ?? 0
                }
            }
        }

        let bodyStart = range.upperBound
        let availableBodyCount = data.count - bodyStart
        if !allowPartialBody && availableBodyCount < contentLength {
            return nil
        }

        let endIdx = min(data.count, bodyStart + max(0, contentLength))
        let body = contentLength > 0 ? Data(data[bodyStart..<endIdx]) : Data()
        return HTTPRequest(method: method, path: path, body: body)
    }

    private func dispatchRequest(_ request: HTTPRequest, on connection: NWConnection) {
        guard let handler = requestHandler else {
            send(response: .error("server_not_ready", statusCode: 503, statusText: "Service Unavailable"), on: connection)
            return
        }
        DispatchQueue.main.async {
            handler(request) { response in
                self.queue.async {
                    self.send(response: response, on: connection)
                }
            }
        }
    }

    private func send(response: HTTPResponse, on connection: NWConnection) {
        var header = "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(response.body.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n"
        header += "\r\n"

        var wire = Data(header.utf8)
        wire.append(response.body)

        connection.send(content: wire, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
