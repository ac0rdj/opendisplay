import Foundation
import Network

// The pen's own TCP connection (PROTOCOL.md 6.12), port + 3. On the main
// connection the computer reads input on the queue that also captures,
// compares and encodes the picture, so a pen sample could wait for a frame.
// Here it is read on a queue that does nothing else.

enum PenLane {
    static let helloPortKey = "penPort"
    static let helloTokenKey = "penToken"
    static let helloType = "penHello"
    static let maxFrameBytes = 1 << 16
    static func port(forMainPort port: UInt16) -> UInt16 { port &+ 3 }

    static func frame(_ message: [String: Any]) -> Data? {
        guard let payload = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        var length = UInt32(payload.count).bigEndian
        var out = Data(bytes: &length, count: 4)
        out.append(payload)
        return out
    }

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        return params
    }

    /// Reads one length-prefixed frame after another until the connection ends.
    static func read(_ conn: NWConnection, onFrame: @escaping (Data) -> Void, onEnd: @escaping () -> Void) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { head, _, _, _ in
            guard let head, head.count == 4 else { return onEnd() }
            let length = head.reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, length <= maxFrameBytes else { return onEnd() }
            conn.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, _ in
                guard let body, body.count == length else { return onEnd() }
                onFrame(body)
                read(conn, onFrame: onFrame, onEnd: onEnd)
            }
        }
    }
}

/// The iPad's end: listens, admits the computer that knows this hello's
/// token, and sends the pen to it.
final class PenLaneListener {
    private let queue = DispatchQueue(label: "receiver.pen", qos: .userInteractive)
    private let lock = NSLock()
    private var offer: (port: UInt16, token: String)?
    private var live: NWConnection?
    private var listener: NWListener?
    var onAvailabilityChange: (() -> Void)?

    /// What the hello announces; nil until the listener is up.
    var announcement: (port: UInt16, token: String)? { lock.withLock { offer } }
    var isReady: Bool { lock.withLock { live != nil } }

    func start(port: UInt16) {
        queue.async { [self] in
            guard listener == nil, let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let params = PenLane.parameters()
            params.allowLocalEndpointReuse = true
            guard let nw = try? NWListener(using: params, on: nwPort) else {
                Log.info("pen lane: cannot listen on tcp :\(port), using the main connection")
                return
            }
            let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            listener = nw
            nw.newConnectionHandler = { [weak self] in self?.admit($0, token: token) }
            nw.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.lock.withLock { self.offer = (port, token) }
                    self.onAvailabilityChange?()
                case .failed(let error):
                    Log.info("pen lane: listener failed: \(error)")
                    self.close()
                    self.onAvailabilityChange?()
                default: break
                }
            }
            nw.start(queue: queue)
        }
    }

    func stop() { queue.async { self.close() } }

    /// False when there is no lane: send it on the main connection instead.
    func send(_ message: [String: Any]) -> Bool {
        guard let conn = lock.withLock({ live }), let frame = PenLane.frame(message) else { return false }
        conn.send(content: frame, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.drop(conn) }
        })
        return true
    }

    private func close() {
        listener?.cancel()
        listener = nil
        let old: NWConnection? = lock.withLock {
            defer { live = nil; offer = nil }
            return live
        }
        old?.cancel()
    }

    private func admit(_ conn: NWConnection, token: String) {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.drop(conn)
            default: break
            }
        }
        conn.start(queue: queue)
        var admitted = false
        PenLane.read(conn, onFrame: { [weak self] body in
            guard let self, !admitted else { return }
            guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  obj["type"] as? String == PenLane.helloType, obj["token"] as? String == token else {
                conn.cancel()
                return
            }
            admitted = true
            let old: NWConnection? = self.lock.withLock {
                defer { self.live = conn }
                return self.live
            }
            old?.cancel()
            Log.info("pen lane: connected")
        }, onEnd: { conn.cancel() })
        queue.asyncAfter(deadline: .now() + 5) { if !admitted { conn.cancel() } }
    }

    private func drop(_ conn: NWConnection) {
        let was = lock.withLock { () -> Bool in
            guard live === conn else { return false }
            live = nil
            return true
        }
        if was { Log.info("pen lane: closed") }
    }
}
