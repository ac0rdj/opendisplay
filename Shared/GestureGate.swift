import Foundation

/// Holds back a pinch or a turn until it is clearly meant, then passes on
/// changes from that point. Two fingers panning always wobble a little; without
/// this every pan would also zoom and tilt the canvas. Only the
/// threshold itself is held back: a fast turn that crosses it in one big step
/// keeps the rest of that step.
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
            last = value < 0 ? -threshold : threshold
            return .began
        }
        defer { last = value }
        return .changed(value - last)
    }

    /// Open without waiting: the fingers already zoom or turn, so the other
    /// half of the movement is meant too. It starts from `value`, not a jump.
    /// True when this opened it.
    mutating func join(at value: Double) -> Bool {
        guard !isOpen else { return false }
        isOpen = true
        last = value
        return true
    }

    /// True when it had opened, so there is something to end.
    mutating func close() -> Bool {
        defer { isOpen = false; last = 0 }
        return isOpen
    }
}
