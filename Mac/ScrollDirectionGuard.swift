import CoreGraphics
import Foundation

/// Keeps a pan going the way the fingers go when a utility such as Scroll
/// Reverser flips scroll events. It takes ours for a mouse wheel's. macOS
/// offers no way past such an event tap, so this tags our events, looks at
/// what comes out behind the taps, and sends the opposite if they are flipped.
final class ScrollDirectionGuard: @unchecked Sendable {
    static let shared = ScrollDirectionGuard()

    /// The flip one axis suffers, learned from what was posted and what arrived.
    struct Axis: Equatable {
        private(set) var flipped = false

        func corrected(_ delta: Int32) -> Int32 { flipped ? -delta : delta }

        mutating func observe(posted: Int64, arrived: Int64) {
            guard posted != 0, arrived != 0 else { return }
            flipped = (posted > 0) != (arrived > 0)
        }
    }

    private static let mark: Int64 = 0x0D15_5C00
    private static let defaultsKeys = (x: "scrollFlippedX", y: "scrollFlippedY")
    private let lock = NSLock()
    private var x = Axis(), y = Axis()
    private var tap: CFMachPort?

    private init() {
        // Remembered, so only the first pan ever can start the wrong way.
        if UserDefaults.standard.bool(forKey: Self.defaultsKeys.x) { x.observe(posted: 1, arrived: -1) }
        if UserDefaults.standard.bool(forKey: Self.defaultsKeys.y) { y.observe(posted: 1, arrived: -1) }
    }

    /// Listens behind every other tap. Needs the Accessibility grant that
    /// posting events needs anyway; without it nothing is corrected.
    func start() {
        DispatchQueue.main.async { [self] in
            guard tap == nil else { return }
            let callback: CGEventTapCallBack = { _, type, event, _ in
                if type == .scrollWheel {
                    ScrollDirectionGuard.shared.arrived(event)
                } else if type == .tapDisabledByTimeout, let tap = ScrollDirectionGuard.shared.tap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }
            guard let port = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap,
                                               options: .listenOnly,
                                               eventsOfInterest: 1 << CGEventType.scrollWheel.rawValue,
                                               callback: callback, userInfo: nil) else { return }
            tap = port
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        }
    }

    func corrected(dx: Int32, dy: Int32) -> (dx: Int32, dy: Int32) {
        lock.withLock { (x.corrected(dx), y.corrected(dy)) }
    }

    /// Two bits per axis say which way the event went out.
    static func tag(dx: Int32, dy: Int32) -> Int64 {
        mark | Int64(dx.signum() + 1) << 2 | Int64(dy.signum() + 1)
    }

    static func posted(in tag: Int64) -> (dx: Int64, dy: Int64)? {
        guard tag & ~0xF == mark else { return nil }
        return ((tag >> 2 & 3) - 1, (tag & 3) - 1)
    }

    private func arrived(_ event: CGEvent) {
        guard let sent = Self.posted(in: event.getIntegerValueField(.eventSourceUserData)) else { return }
        let gotX = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        let gotY = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        let changed: (Bool, Bool)? = lock.withLock {
            let before = (x, y)
            x.observe(posted: sent.dx, arrived: gotX)
            y.observe(posted: sent.dy, arrived: gotY)
            return before == (x, y) ? nil : (x.flipped, y.flipped)
        }
        guard let changed else { return }
        Log.info("scroll: another app reverses our events (x \(changed.0), y \(changed.1)), correcting")
        UserDefaults.standard.set(changed.0, forKey: Self.defaultsKeys.x)
        UserDefaults.standard.set(changed.1, forKey: Self.defaultsKeys.y)
    }
}
