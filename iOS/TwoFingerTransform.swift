import UIKit

/// Pan, zoom and turn from the same two fingers. UIKit's own recognizers do
/// not do this reliably: when the fingers spread quickly, the pinch wins and
/// the turn is never reported, however far they turn.
final class TwoFingerTransform: UIGestureRecognizer {
    /// Since the fingers landed: where their middle went, the natural
    /// logarithm of the zoom, and radians turned, clockwise on the glass.
    struct Sample {
        var time: TimeInterval
        var centre: CGPoint
        var logScale = 0.0, rotation = 0.0
    }
    /// What the newest touch event brought, oldest first: the panel samples
    /// the fingers faster than UIKit reports them.
    private(set) var samples: [Sample] = []
    var latest: Sample? { samples.last }
    /// Zoom or turn that starts the gesture; less is left to pan and tap.
    var startLogScale = 0.02, startRotation = Double.pi / 180 * 3

    private var fingers: [UITouch] = []
    private var filter = TwoFingerFilter()
    private var landed: TwoFingerFilter.Pose?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if fingers.isEmpty { samples = [] }
        for touch in touches {
            if fingers.count < 2 { fingers.append(touch) } else { ignore(touch, for: event) }
        }
        guard fingers.count == 2, landed == nil else { return }
        let a = fingers[0].location(in: view), b = fingers[1].location(in: view)
        let time = max(fingers[0].timestamp, fingers[1].timestamp)
        let pose = filter.filter(a, b, at: time)
        landed = pose
        samples = [Sample(time: time, centre: pose.centre)]
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard fingers.count == 2, let landed else { return }
        let last = samples.last?.time ?? 0
        let new = event.pairs(fingers[0], fingers[1], in: view).filter { $0.time > last }.map { pair in
            let pose = filter.filter(pair.a, pair.b, at: pair.time)
            return Sample(time: pair.time, centre: pose.centre,
                          logScale: log(pose.distance / landed.distance), rotation: pose.angle - landed.angle)
        }
        guard let now = new.last else { return }
        samples = new
        if state == .began || state == .changed {
            state = .changed
        } else if abs(now.logScale) >= startLogScale || abs(now.rotation) >= startRotation {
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
        filter = TwoFingerFilter()
        landed = nil
    }
}

extension UIEvent {
    /// Where both fingers were at every moment the panel looked at either.
    func pairs(_ a: UITouch, _ b: UITouch, in view: UIView?) -> [(time: TimeInterval, a: CGPoint, b: CGPoint)] {
        let ofA = samples(for: a), ofB = samples(for: b)
        func place(_ all: [UITouch], at time: TimeInterval) -> CGPoint {
            // A finger that rests has nothing new; it is where it was.
            (all.last { $0.timestamp <= time + 0.002 } ?? all[0]).location(in: view)
        }
        return (ofA.count >= ofB.count ? ofA : ofB).map { ($0.timestamp, place(ofA, at: $0.timestamp), place(ofB, at: $0.timestamp)) }
    }
}
