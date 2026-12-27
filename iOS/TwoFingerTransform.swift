import UIKit

/// Zoom and turn from the same two fingers. UIKit's own pair of recognizers
/// does not do this reliably: when the fingers spread quickly, the pinch wins
/// and the turn is never reported, however far they turn.
final class TwoFingerTransform: UIGestureRecognizer {
    /// Natural logarithm of the zoom since the fingers landed.
    private(set) var logScale = 0.0
    /// Radians turned since the fingers landed, clockwise on the glass.
    private(set) var rotation = 0.0
    /// Zoom or turn that starts the gesture; less is left to pan and tap.
    var startLogScale = 0.02, startRotation = Double.pi / 180 * 3

    private var fingers: [UITouch] = []
    private var distance = 0.0, angle = 0.0

    private func measure() -> (distance: Double, angle: Double) {
        let a = fingers[0].location(in: view), b = fingers[1].location(in: view)
        return (max(hypot(b.x - a.x, b.y - a.y), 1), atan2(b.y - a.y, b.x - a.x))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            if fingers.count < 2 { fingers.append(touch) } else { ignore(touch, for: event) }
        }
        if fingers.count == 2 { (distance, angle) = measure() }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard fingers.count == 2 else { return }
        let now = measure()
        logScale += log(now.distance / distance)
        // The short way round, so passing ±180° is not a full turn back.
        rotation += remainder(now.angle - angle, 2 * .pi)
        (distance, angle) = now
        if state == .began || state == .changed {
            state = .changed
        } else if abs(logScale) >= startLogScale || abs(rotation) >= startRotation {
            state = .began
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(.ended) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(.cancelled) }

    private func finish(_ end: UIGestureRecognizer.State) {
        state = state == .began || state == .changed ? end : .failed
    }

    override func reset() {
        super.reset()
        fingers = []
        logScale = 0
        rotation = 0
    }
}
