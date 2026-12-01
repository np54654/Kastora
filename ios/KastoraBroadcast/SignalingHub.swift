// PIN check, single-viewer rule and message routing. See docs/protocol.md.
// Not thread safe on its own: LocalServer calls it only on its serial queue.
import Foundation

protocol ViewerSocket: AnyObject {
    var address: String { get }
    func send(_ message: [String: Any])
    func close()
}

protocol SignalingDelegate: AnyObject {
    func viewerJoined(transport: String, name: String)
    func viewerAnswer(sdp: String)
    func viewerCandidate(_ candidate: String, sdpMid: String, sdpMLineIndex: Int32)
    func viewerStats(latencyMs: Int?, width: Int, height: Int, fps: Int)
    func viewerLeft()
}

final class SignalingHub {
    let pin = String(format: "%04d", Int.random(in: 0..<10_000))
    var settings: () -> [String: Any] = { [:] }
    weak var delegate: SignalingDelegate?

    private static let attemptsPerAddress = 5
    private static let attemptsPerSession = 20
    private static let lockSeconds: TimeInterval = 60

    private var viewer: ViewerSocket?
    private var token: String?
    private var failures = 0
    private var attempts: [String: (count: Int, lockedUntil: TimeInterval)] = [:]
    /// Sockets that already passed `hello`; a replaced one must stay ignored.
    private var greeted = Set<ObjectIdentifier>()

    func sendToViewer(_ message: [String: Any]) {
        viewer?.send(message)
    }

    func isValid(token candidate: String?) -> Bool {
        guard let token, let candidate else { return false }
        return Self.sameText(token, candidate)
    }

    func stop() {
        guard let current = viewer else { return }
        drop(current)
        current.send(["type": "bye", "reason": "stopped"])
        current.close()
    }

    func closed(_ socket: ViewerSocket) {
        drop(socket)
        greeted.remove(ObjectIdentifier(socket))
    }

    func receive(_ text: String, from socket: ViewerSocket) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
              let message = object as? [String: Any],
              let type = message["type"] as? String else {
            return reject(socket, "protocol")
        }
        guard greeted.contains(ObjectIdentifier(socket)) else { return hello(message, socket) }
        guard viewer === socket else { return }

        switch type {
        case "ping":
            socket.send(["type": "pong", "t": message["t"] ?? 0])
        case "answer":
            if let sdp = message["sdp"] as? String { delegate?.viewerAnswer(sdp: sdp) }
        case "candidate":
            if let candidate = message["candidate"] as? String {
                delegate?.viewerCandidate(
                    candidate,
                    sdpMid: message["sdpMid"] as? String ?? "",
                    sdpMLineIndex: Int32(truncatingIfNeeded: message["sdpMLineIndex"] as? Int ?? 0))
            }
        case "stats":
            delegate?.viewerStats(
                latencyMs: message["latencyMs"] as? Int,
                width: message["width"] as? Int ?? 0,
                height: message["height"] as? Int ?? 0,
                fps: message["fps"] as? Int ?? 0)
        default:
            break
        }
    }

    private func hello(_ message: [String: Any], _ socket: ViewerSocket) {
        guard message["type"] as? String == "hello",
              let transport = message["transport"] as? String,
              transport == "webrtc" || transport == "mjpeg" else {
            return reject(socket, "protocol")
        }
        let now = ProcessInfo.processInfo.systemUptime
        var record = attempts[socket.address] ?? (count: 0, lockedUntil: 0)
        if failures >= Self.attemptsPerSession || record.lockedUntil > now {
            return reject(socket, "locked")
        }
        guard Self.sameText(pin, message["pin"] as? String ?? "") else {
            failures += 1
            record.count += 1
            if record.count >= Self.attemptsPerAddress {
                record = (count: 0, lockedUntil: now + Self.lockSeconds)
            }
            attempts[socket.address] = record
            return reject(socket, "bad_pin")
        }
        attempts[socket.address] = nil

        if let previous = viewer {
            guard previous.address == socket.address else { return reject(socket, "busy") }
            drop(previous)
            previous.send(["type": "bye", "reason": "replaced"])
            previous.close()
        }

        // The default Swift generator is cryptographically secure on Apple platforms.
        let newToken = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        token = newToken
        viewer = socket
        greeted.insert(ObjectIdentifier(socket))
        socket.send(["type": "welcome", "token": newToken, "transport": transport, "settings": settings()])
        let name = String((message["name"] as? String ?? "Screen").prefix(40))
        delegate?.viewerJoined(transport: transport, name: name)
    }

    private func reject(_ socket: ViewerSocket, _ code: String) {
        socket.send(["type": "error", "code": code])
        socket.close()
    }

    private func drop(_ socket: ViewerSocket) {
        guard viewer === socket else { return }
        viewer = nil
        token = nil
        delegate?.viewerLeft()
    }

    private static func sameText(_ a: String, _ b: String) -> Bool {
        let left = Array(a.utf8), right = Array(b.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
