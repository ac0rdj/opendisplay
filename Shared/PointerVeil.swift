import Foundation

/// Keeps the pointer out of sight while someone draws.
///
/// A stroke hides it, and it stays hidden between strokes. The computer moves
/// the pointer because of the pen and the fingers, so only movement well after
/// the last touch counts as a mouse or trackpad and brings it back.
struct PointerVeil {
    /// How long the computer's reports may still trail a touch.
    static let settle: TimeInterval = 0.5
    /// Share of the picture the pointer must travel to count as moved.
    static let threshold = 0.004

    private(set) var isHiding = false
    private var lastTouch = -Double.infinity
    private var rest: (x: Double, y: Double)?

    mutating func penTouched(at time: TimeInterval) {
        isHiding = true
        noteTouch(at: time)
    }

    /// Fingers never hide the pointer; they only must not bring it back.
    mutating func noteTouch(at time: TimeInterval) {
        lastTouch = time
        rest = nil
    }

    /// The pen is over the glass, not on it: show where it would land.
    mutating func penHovered() { isHiding = false }

    /// The computer reports where the pointer is.
    mutating func reported(x: Double, y: Double, at time: TimeInterval) {
        guard isHiding else { return }
        guard time - lastTouch > Self.settle, let rest else {
            self.rest = (x, y)
            return
        }
        if abs(x - rest.x) > Self.threshold || abs(y - rest.y) > Self.threshold { isHiding = false }
    }
}
