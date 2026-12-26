import Foundation

/// Apple Pencil force to tablet pressure.
///
/// UIKit reports 1.0 for an average touch and up to about 4.17, so force over
/// its maximum puts normal handwriting at a quarter of the range. The curve
/// lifts that to near the middle, as pen tablets do.
struct PenCurve: Equatable {
    /// Force (0...1 of the maximum) below which nothing is drawn.
    var threshold = 0.0
    /// Force that already counts as full pressure.
    var full = 0.75
    /// Below 1 a light hand reaches more of the range, above 1 less.
    var gamma = 0.7

    static let keyFirmness = "penFirmness"
    static let keyThreshold = "penThreshold"
    static let defaultFirmness = 0.35

    init(threshold: Double = 0, full: Double = 0.75, gamma: Double = 0.7) {
        self.threshold = threshold
        self.full = full
        self.gamma = gamma
    }

    /// `firmness` 0 (light hand) ... 1 (heavy hand).
    init(firmness: Double, threshold: Double) {
        let f = min(max(firmness, 0), 1)
        self.init(threshold: min(max(threshold, 0), 0.2), full: 0.6 + 0.4 * f, gamma: 0.5 + f * 0.9)
    }

    func pressure(_ force: Double) -> Double {
        guard force.isFinite, force > threshold, full > threshold else { return 0 }
        return pow(min((force - threshold) / (full - threshold), 1), gamma)
    }

    /// Force across the glass from force along the barrel. Without it a
    /// slanted pen reads lighter than an upright one pushed as hard. The
    /// correction stops at 45°, where the noise would grow faster than the signal.
    static func perpendicular(force: Double, altitude: Double) -> Double {
        min(force / sin(min(max(altitude, .pi / 4), .pi / 2)), 1)
    }
}
