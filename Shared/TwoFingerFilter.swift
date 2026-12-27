import CoreGraphics
import Foundation

/// The "1 euro" filter (Casiez et al., 2012): steady while a value rests,
/// quick while it moves. Slow movement shows every wobble but no lag; fast
/// movement hides wobble but shows lag.
struct SpeedFilter {
    /// Hz at rest, and how many more per unit of speed.
    var rest: Double, perSpeed: Double
    private var value: Double?, raw = 0.0, speed = 0.0

    init(rest: Double, perSpeed: Double) { self.rest = rest; self.perSpeed = perSpeed }

    private static func share(_ hz: Double, _ dt: Double) -> Double { 1 - exp(-2 * .pi * hz * dt) }

    mutating func filter(_ new: Double, dt: Double) -> Double {
        guard let old = value, dt > 0 else { value = value ?? new; raw = new; return value! }
        speed += ((new - raw) / dt - speed) * Self.share(6, dt)
        raw = new
        let out = old + (new - old) * Self.share(rest + perSpeed * abs(speed), dt)
        value = out
        return out
    }
}

/// Two fingers as one movement: where their middle is, how far apart they are
/// and at what angle. Filtered finger by finger, noise in one would still zoom
/// and turn the canvas. All of it is measured in points on the glass, so a
/// wobble counts the same whichever way it goes.
struct TwoFingerFilter {
    struct Pose: Equatable {
        var centre: CGPoint
        var distance: Double
        /// Radians, unwrapped: passing half a turn is no jump back.
        var angle: Double

        var fingers: (CGPoint, CGPoint) {
            let dx = cos(angle) * distance / 2, dy = sin(angle) * distance / 2
            return (CGPoint(x: centre.x - dx, y: centre.y - dy), CGPoint(x: centre.x + dx, y: centre.y + dy))
        }
    }

    static let rest = 5.0, perSpeed = 0.06

    private var x = SpeedFilter(rest: rest, perSpeed: perSpeed), y = SpeedFilter(rest: rest, perSpeed: perSpeed)
    private var apart = SpeedFilter(rest: rest, perSpeed: perSpeed), along = SpeedFilter(rest: rest, perSpeed: perSpeed)
    private var last: (time: TimeInterval, angle: Double, arc: Double)?

    /// The first call returns the fingers as they are, so nothing jumps.
    mutating func filter(_ a: CGPoint, _ b: CGPoint, at time: TimeInterval) -> Pose {
        let distance = max(hypot(b.x - a.x, b.y - a.y), 1), angle = atan2(b.y - a.y, b.x - a.x)
        let dt = last.map { time - $0.time } ?? 0
        var turned = angle, arc = 0.0
        if let last {
            turned = last.angle + remainder(angle - last.angle, 2 * .pi)
            // How far the fingertips went round, in points.
            arc = last.arc + (turned - last.angle) * distance / 2
        }
        last = (time, turned, arc)
        let steady = along.filter(arc, dt: dt)
        return Pose(centre: CGPoint(x: x.filter((a.x + b.x) / 2, dt: dt), y: y.filter((a.y + b.y) / 2, dt: dt)),
                    distance: apart.filter(distance, dt: dt),
                    angle: turned - (arc - steady) * 2 / distance)
    }
}
