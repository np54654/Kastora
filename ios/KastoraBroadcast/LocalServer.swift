// HTTP, WebSocket and MJPEG on one port, bound to a single local address.
// Everything here runs on `queue`.
import CryptoKit
import Foundation
import Network

final class LocalServer {
    private static let ports: ClosedRange<UInt16> = 8080...8089
    private static let maxClients = 24

    let queue: DispatchQueue
    let hub: SignalingHub
    private let ip: String
    private let deviceName: String
    private let asset: (String) -> Data?
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: HTTPClient] = [:]

    var hasMjpegViewers: Bool { clients.values.contains { $0.isStreaming } }

    init(ip: String, deviceName: String, hub: SignalingHub, queue: DispatchQueue,
         asset: @escaping (String) -> Data?) {
        self.ip = ip
        self.deviceName = deviceName
        self.hub = hub
        self.queue = queue
        self.asset = asset
    }

    /// Tries each port in turn and reports the one that worked.
    func start(completion: @escaping (Result<UInt16, Error>) -> Void) {
        listen(on: Self.ports.lowerBound, completion: completion)
    }

    private func listen(on port: UInt16, completion: @escaping (Result<UInt16, Error>) -> Void) {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!)

        let next = { [weak self] (error: Error) in
            if port < Self.ports.upperBound {
                self?.listen(on: port + 1, completion: completion)
            } else {
                completion(.failure(error))
            }
        }

        do {
            let candidate = try NWListener(using: parameters)
            candidate.service = NWListener.Service(name: "Kastora", type: "_kastora._tcp")
            var ready = false
            candidate.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    ready = true
                    completion(.success(port))
                case .failed(let error):
                    candidate.cancel()
                    if !ready { next(error) }
                default:
                    break
                }
            }
            candidate.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener = candidate
            candidate.start(queue: queue)
        } catch {
            next(error)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        clients.values.forEach { $0.cancel() }
        clients.removeAll()
    }

    /// A viewer that is still sending the previous frame misses this one.
    func publish(frame: Data) {
        clients.values.forEach { $0.send(frame: frame) }
    }

    func endStreams() {
        clients.values.filter { $0.isStreaming }.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < Self.maxClients else { return connection.cancel() }
        let client = HTTPClient(connection: connection, server: self)
        clients[ObjectIdentifier(client)] = client
        client.start()
    }

    fileprivate func remove(_ client: HTTPClient) {
        clients[ObjectIdentifier(client)] = nil
    }

    fileprivate func route(_ client: HTTPClient, path: String, query: String, headers: [String: String]) {
        switch path {
        case "/": file(client, "index.html", "text/html; charset=utf-8")
        case "/receiver.js": file(client, "receiver.js", "text/javascript; charset=utf-8")
        case "/receiver.css": file(client, "receiver.css", "text/css; charset=utf-8")
        case "/api/info":
            let info: [String: Any] = ["app": "Kastora", "protocol": 1, "name": deviceName]
            let body = (try? JSONSerialization.data(withJSONObject: info)) ?? Data()
            client.respond("200 OK", type: "application/json", body: body)
        case "/stream.mjpg":
            let token = query.split(separator: "&").first { $0.hasPrefix("token=") }?.dropFirst(6)
            if hub.isValid(token: token.map(String.init)) {
                client.startStream()
            } else {
                client.respond("403 Forbidden")
            }
        case "/ws": client.upgrade(headers: headers)
        default: client.respond("404 Not Found")
        }
    }

    private func file(_ client: HTTPClient, _ name: String, _ type: String) {
        if let body = asset(name) {
            client.respond("200 OK", type: type, body: body)
        } else {
            client.respond("404 Not Found")
        }
    }
}

/// One TCP connection: a plain request, an MJPEG stream or a WebSocket.
private final class HTTPClient: ViewerSocket {
    private static let maxHead = 8 * 1024
    private static let maxMessage = 256 * 1024

    private enum Phase { case request, socket, stream, closing }

    let address: String
    private let connection: NWConnection
    private weak var server: LocalServer?
    private var phase = Phase.request
    private var buffer = Data()
    private var fragments = Data()
    private var frameInFlight = false
    private var lastReceived = ProcessInfo.processInfo.systemUptime

    var isStreaming: Bool { phase == .stream }

    init(connection: NWConnection, server: LocalServer) {
        self.connection = connection
        self.server = server
        if case let .hostPort(host, _) = connection.endpoint {
            address = "\(host)"
        } else {
            address = "unknown"
        }
    }

    func start() {
        guard let server else { return }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        connection.start(queue: server.queue)
        receive()
        watchIdle(limit: 10)
    }

    func cancel() {
        connection.cancel()
    }

    /// Closes quiet sockets: 10 s to send a request, 30 s between WebSocket messages.
    private func watchIdle(limit: TimeInterval) {
        server?.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.phase == .request || self.phase == .socket else { return }
            let allowed: TimeInterval = self.phase == .socket ? 30 : 10
            if ProcessInfo.processInfo.systemUptime - self.lastReceived > allowed {
                self.cancel()
            } else {
                self.watchIdle(limit: allowed)
            }
        }
    }

    private func finish() {
        guard let server else { return }
        server.hub.closed(self)
        server.remove(self)
        connection.stateUpdateHandler = nil
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lastReceived = ProcessInfo.processInfo.systemUptime
                // An MJPEG viewer has nothing more to say.
                if self.phase != .stream {
                    self.buffer.append(data)
                    self.consume()
                }
            }
            if done || error != nil {
                self.cancel()
            } else if self.phase != .closing {
                self.receive()
            }
        }
    }

    private func consume() {
        if phase == .request { parseRequest() }
        if phase == .socket { parseFrames() }
    }

    private func parseRequest() {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > Self.maxHead { cancel() }
            return
        }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        buffer = Data(buffer[end.upperBound...])
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ").map(String.init)
        guard request.count >= 3, request[0] == "GET" else { return respond("405 Method Not Allowed") }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let target = request[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        server?.route(self, path: String(target[0]),
                      query: target.count > 1 ? String(target[1]) : "", headers: headers)
    }

    func respond(_ status: String, type: String = "text/plain", body: Data = Data()) {
        phase = .closing
        var data = Data(("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n").utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in self?.cancel() })
    }

    // MARK: - MJPEG

    func startStream() {
        phase = .stream
        let head = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=kastora\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        // The receive loop keeps running and notices when the viewer disconnects.
    }

    func send(frame: Data) {
        guard phase == .stream, !frameInFlight else { return }
        frameInFlight = true
        var part = Data("--kastora\r\nContent-Type: image/jpeg\r\nContent-Length: \(frame.count)\r\n\r\n".utf8)
        part.append(frame)
        part.append(Data("\r\n".utf8))
        connection.send(content: part, completion: .contentProcessed { [weak self] error in
            self?.frameInFlight = false
            if error != nil { self?.cancel() }
        })
    }

    // MARK: - WebSocket (RFC 6455)

    func upgrade(headers: [String: String]) {
        let originAllowed = headers["origin"].map { $0 == "http://\(headers["host"] ?? "")" } ?? true
        guard let key = headers["sec-websocket-key"], originAllowed else { return respond("403 Forbidden") }
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n"
        phase = .socket
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
    }

    private func parseFrames() {
        while phase == .socket {
            let bytes = [UInt8](buffer.prefix(14))
            guard bytes.count >= 2 else { return }
            let final = bytes[0] & 0x80 != 0
            let opcode = bytes[0] & 0x0f
            var length = Int(bytes[1] & 0x7f)
            var offset = 2
            if length == 126 {
                guard bytes.count >= 4 else { return }
                length = Int(bytes[2]) << 8 | Int(bytes[3])
                offset = 4
            } else if length == 127 {
                guard bytes.count >= 10 else { return }
                // Anything using the upper four bytes is far over the limit.
                guard bytes[2...5].allSatisfy({ $0 == 0 }) else { return cancel() }
                length = bytes[6...9].reduce(0) { $0 << 8 | Int($1) }
                offset = 10
            }
            guard bytes[1] & 0x80 != 0, length + fragments.count <= Self.maxMessage else { return cancel() }
            let total = offset + 4 + length
            guard buffer.count >= total else { return }

            let frame = [UInt8](buffer.prefix(total))
            buffer = Data(buffer.dropFirst(total))
            var payload = Array(frame[(offset + 4)...])
            for i in payload.indices { payload[i] ^= frame[offset + i % 4] }

            switch opcode {
            case 0x0, 0x1:
                fragments.append(contentsOf: payload)
                if final {
                    let text = String(decoding: fragments, as: UTF8.self)
                    fragments = Data()
                    server?.hub.receive(text, from: self)
                }
            case 0x8:
                close()
            case 0x9:
                write(opcode: 0xA, payload: Data(payload))
            default:
                break
            }
        }
    }

    func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        write(opcode: 0x1, payload: data)
    }

    func close() {
        guard phase == .socket else { return }
        write(opcode: 0x8, payload: Data())
        phase = .closing
        // Queued behind the messages above, so a final "error" or "bye" still arrives.
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in self?.cancel() })
    }

    private func write(opcode: UInt8, payload: Data) {
        guard phase == .socket else { return }
        var data = Data([0x80 | opcode])
        if payload.count < 126 {
            data.append(UInt8(payload.count))
        } else if payload.count < 65_536 {
            data.append(contentsOf: [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xff)])
        } else {
            data.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                data.append(UInt8((UInt64(payload.count) >> UInt64(shift)) & 0xff))
            }
        }
        data.append(payload)
        connection.send(content: data, completion: .contentProcessed { _ in })
    }
}
