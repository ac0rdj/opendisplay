import Foundation
import Network

/// The Mac's end of the pen lane (Shared/PenLane.swift): dials the port the
/// hello offered and hands each message over on its own queue.
final class PenLaneClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "sender.pen", qos: .userInteractive)
    private let onMessage: ([String: Any]) -> Void
    private let onLost: () -> Void
    // On `queue`.
    private var target: (dial: AudioDial, port: UInt16, token: String)?
    private var connection: NWConnection?
    private var attempt = 0
    private var retryDelay = 0.25
    /// The lane carried input, so losing it can leave a pen or key down. A
    /// failed redial must not: the pen may be drawing over the main connection.
    private var greeted = false

    /// Both callbacks run on the lane's queue.
    init(onMessage: @escaping ([String: Any]) -> Void, onLost: @escaping () -> Void) {
        self.onMessage = onMessage
        self.onLost = onLost
    }

    func update(dial: AudioDial, port: UInt16, token: String) {
        queue.async { [self] in
            if let target, target.dial == dial, target.port == port, target.token == token { return }
            target = (dial, port, token)
            retryDelay = 0.25
            redial()
        }
    }

    func stop() {
        queue.async { [self] in
            target = nil
            attempt += 1
            connection?.cancel()
            connection = nil
            endInput()
        }
    }

    private func redial() {
        attempt += 1
        let mine = attempt
        connection?.cancel()
        connection = nil
        endInput()
        guard let target else { return }
        switch target.dial {
        case .usb(let udid):
            Task { [weak self, queue] in
                let conn = try? await Usbmux.dial(udid: udid, port: target.port, queue: queue)
                queue.async {
                    guard let self, self.attempt == mine else { conn?.cancel(); return }
                    if let conn { self.adopt(conn, attempt: mine, live: true) } else { self.lost(attempt: mine) }
                }
            }
        case .tcp(let host):
            guard let port = NWEndpoint.Port(rawValue: target.port) else { return }
            let conn = NWConnection(host: host, port: port, using: PenLane.parameters())
            adopt(conn, attempt: mine, live: false)
        }
    }

    /// A usbmuxd pipe is already open; a TCP dial reports `.ready` later.
    private func adopt(_ conn: NWConnection, attempt mine: Int, live: Bool) {
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: if !live { self?.greet(conn, attempt: mine) }
            case .failed, .cancelled: self?.lost(attempt: mine)
            case .waiting: conn.cancel()
            default: break
            }
        }
        if live { greet(conn, attempt: mine) } else { conn.start(queue: queue) }
    }

    private func greet(_ conn: NWConnection, attempt mine: Int) {
        guard let target, attempt == mine,
              let hello = PenLane.frame(["type": PenLane.helloType, "token": target.token]) else { return }
        conn.send(content: hello, completion: .contentProcessed { _ in })
        retryDelay = 0.25
        greeted = true
        Log.info("pen lane: connected")
        PenLane.read(conn, onFrame: { [weak self] body in
            guard let self, self.attempt == mine,
                  let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
            self.onMessage(message)
        }, onEnd: { [weak self] in self?.lost(attempt: mine) })
    }

    private func endInput() {
        guard greeted else { return }
        greeted = false
        onLost()
    }

    private func lost(attempt mine: Int) {
        guard attempt == mine else { return }
        attempt += 1
        let next = attempt
        connection?.cancel()
        connection = nil
        endInput()
        queue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self, self.attempt == next, self.target != nil else { return }
            self.redial()
        }
        retryDelay = min(retryDelay * 2, 5)
    }
}
