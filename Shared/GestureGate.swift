import Foundation

/// Holds back a pinch or a turn until it is clearly meant, then passes on
/// changes from that point. Two fingers panning always wobble a little; without
/// this every pan would also zoom and tilt the canvas. Starting from the
/// crossing point, not from zero, keeps the canvas from jumping.
struct GestureGate {
    let threshold: Double
    private(set) var isOpen = false
    private var last = 0.0

    init(threshold: Double) { self.threshold = threshold }

    enum Step: Equatable { case waiting, began, changed(Double) }

    /// `value` is the total since the fingers landed; the step is the change.
    mutating func update(_ value: Double) -> Step {
        guard isOpen else {
            guard abs(value) >= threshold else { return .waiting }
            isOpen = true
            last = value
            return .began
        }
        defer { last = value }
        return .changed(value - last)
    }

    /// True when it had opened, so there is something to end.
    mutating func close() -> Bool {
        defer { isOpen = false; last = 0 }
        return isOpen
    }
}
