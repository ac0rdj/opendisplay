import Foundation

/// Holds a stroke light until its force can be believed.
///
/// The Pencil's own force reading comes by radio, a moment after the first
/// contact. Until then UIKit gives a stand-in, and a stroke that opens with a
/// blot looks wrong. UIKit marks nearly every later sample as an estimate too,
/// so the mark alone must never keep a stroke light: that made whole lines
/// thin and even.
struct PenForce {
    /// Highest pressure while the force is a stand-in.
    static let start = 0.08
    /// No stand-in lasts longer than this, whatever UIKit says.
    static let patience = 0.03
    /// Once believed, the limit goes from `start` to full in this time.
    static let rise = 0.025

    private var began: TimeInterval?
    private var standIn = 0.0
    private var believedAt: TimeInterval?

    /// UIKit delivered the Pencil's own reading.
    mutating func readingArrived(at time: TimeInterval) {
        if began != nil, believedAt == nil { believedAt = time }
    }

    /// `force` is raw, `pressure` the same through the curve; both 0...1.
    mutating func pressure(_ pressure: Double, force: Double, estimated: Bool, at time: TimeInterval) -> Double {
        guard let began else {
            self.began = time
            standIn = force
            if !estimated { believedAt = -.infinity }
            return estimated ? min(pressure, Self.start) : pressure
        }
        if believedAt == nil, !estimated || abs(force - standIn) > 0.002 || time - began >= Self.patience {
            believedAt = min(time, began + Self.patience)
        }
        guard let believedAt else { return min(pressure, Self.start) }
        return min(pressure, Self.start + (1 - Self.start) * max(time - believedAt, 0) / Self.rise)
    }
}
