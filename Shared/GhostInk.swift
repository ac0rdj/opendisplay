import Foundation

/// The piece of a stroke the computer has not drawn yet.
///
/// The iPad knows where the pen is long before the computer's ink arrives.
/// This watches the picture under the pen: once the pixels there change to one
/// steady colour, that is the brush, and the gap between the newest real ink
/// and the pen tip can be filled in with it. The real ink replaces the filler
/// as it arrives.
///
/// It learns only from the picture, so it needs nothing from the drawing app.
/// A wrong line is worse than a late one: for a brush it cannot copy (soft,
/// grainy, smoothed by the app) and for anything that is not ink (a lasso, a
/// slider, a pan) it draws nothing. `tools/ghost-ink` scores it.
/// Not thread-safe; coordinates are picture pixels.
struct GhostInk {
    typealias Reader = (_ x: Int, _ y: Int) -> YCbCr?

    struct Ink: Equatable {
        var points: [CGPoint]
        /// The line's width at each point.
        var widths: [Double]
        var colour: YCbCr
    }

    private struct Sample {
        let at: CGPoint
        let time: Double
        let pressure: Double
        /// The picture there before the ink; nil off the picture.
        let before: YCbCr?
    }

    /// Smallest colour change that counts as ink: above codec noise.
    static let inkThreshold = 30
    /// Most spread between recent ink colours that is still one brush.
    static let steadyThreshold = 36
    static let samplesToTrust = 3
    /// Real ink reaches the glass a frame or two after it reaches this code;
    /// the filler stays under it that long so no gap shows.
    static let handover = 0.045
    /// No new ink under a moving pen for this long: stop guessing.
    static let patience = 0.15
    /// The last stroke's brush is good for the start of the next one, if that
    /// is soon and near: further off it may be a palette or a slider.
    static let styleLifetime = 1.5, styleReach = 500.0
    static let maxWidth = 160.0
    /// Longest guess past the last pen sample, about 4 mm on an iPad.
    static let furthestGuess = 40.0
    /// Signs of a brush that cannot be copied before giving up on it.
    static let strikesToStop = 2, mostStrikes = 6

    private var samples: [Sample] = []
    private var confirmed = -1
    /// When each stretch was confirmed, for the handover delay.
    private var confirmations: [(time: Double, index: Int)] = []
    private var colours: [YCbCr] = []
    private var widths = BrushWidth()
    private var measuredTo = 0
    /// Kept from stroke to stroke; good ink takes them back one by one.
    private var strikes = 0
    /// The last stroke's ink stopped short of where the pen lifted: the app
    /// smooths lines and leaves them behind the pen.
    private var stopsShort = false
    private var carried: (colour: YCbCr, learnedAt: Double)?
    private var startedAt = 0.0
    private var lastConfirmation = 0.0
    private(set) var drawing = false
    /// Pen sample to ink-in-picture, for the overlay's statistics.
    private(set) var inkDelays: [Double] = []

    mutating func begin(at point: CGPoint, time: Double, pressure: Double = 0.5, read: Reader) {
        let near = samples.contains { hypot($0.at.x - point.x, $0.at.y - point.y) < Self.styleReach }
        if colours.count >= 2, let colour = colours.last { carried = (colour, lastConfirmation) }
        judgeEnd(at: time)
        let lastSeen = max(lastConfirmation, samples.last?.time ?? 0)
        if !near || time - lastSeen >= Self.styleLifetime {
            carried = nil
            widths = BrushWidth()
        }
        samples.removeAll(keepingCapacity: true)
        confirmations.removeAll(keepingCapacity: true)
        colours.removeAll(keepingCapacity: true)
        confirmed = -1
        measuredTo = 0
        startedAt = time
        lastConfirmation = time
        drawing = true
        add(point, time: time, pressure: pressure, read: read)
    }

    mutating func add(_ point: CGPoint, time: Double, pressure: Double = 0.5, read: Reader) {
        guard drawing else { return }
        samples.append(Sample(at: point, time: time, pressure: pressure, before: Self.pixel(point, read)))
    }

    mutating func end() { drawing = false }

    /// Did the last stroke's ink get to its end? Asked when the next begins.
    private mutating func judgeEnd(at time: Double) {
        guard confirmed >= 0, let last = samples.last, time - last.time > 0.2 else { return }
        // A light end may leave no ink at all; look at where the pen still pressed.
        guard let end = samples.lastIndex(where: { $0.pressure > 0.15 }), end > 8 else { return }
        let reached = samples[confirmed].at, wanted = samples[end].at
        stopsShort = confirmed < end && hypot(reached.x - wanted.x, reached.y - wanted.y) > 25
    }

    mutating func cancel() {
        drawing = false
        samples.removeAll(keepingCapacity: true)
        confirmed = -1
        colours.removeAll(keepingCapacity: true)
        carried = nil
    }

    mutating func takeInkDelays() -> [Double] {
        defer { inkDelays.removeAll(keepingCapacity: true) }
        return inkDelays
    }

    /// The picture changed: find how far along the stroke the ink has got.
    mutating func pictureChanged(at time: Double, read: Reader) {
        guard confirmed + 1 < samples.count else { return }
        var reached = confirmed
        for i in (confirmed + 1)..<samples.count where isInked(samples[i], read) { reached = i }
        guard reached > confirmed else { return }
        inkDelays.append(time - samples[reached].time)
        confirmed = reached
        confirmations.append((time, reached))
        lastConfirmation = time
        learn(read: read)
    }

    private static func pixel(_ p: CGPoint, _ read: Reader) -> YCbCr? {
        read(Int(p.x.rounded()), Int(p.y.rounded()))
    }

    private func isInked(_ s: Sample, _ read: Reader) -> Bool {
        guard let before = s.before, let now = Self.pixel(s.at, read) else { return false }
        return now.distance(to: before) >= Self.inkThreshold
    }

    /// Looks at the ink that has arrived, away from its round end, where the
    /// line would seem narrow and its colour thin.
    private mutating func learn(read: Reader) {
        let newest = samples[confirmed].at
        let clear = max((widths.width(at: samples[confirmed].pressure) ?? 4) / 2, 2) + 2
        var last = confirmed
        while last > measuredTo, hypot(samples[last].at.x - newest.x, samples[last].at.y - newest.y) < clear { last -= 1 }
        guard last > measuredTo else { return }
        for i in stride(from: measuredTo + 1, through: last, by: max((last - measuredTo) / 4, 1)) {
            switch look(at: i, read: read) {
            case .ink(let colour, let width):
                colours.append(colour)
                widths.add(width, pressure: samples[i].pressure)
                strikes = max(strikes - 1, 0)
            case .notCopyable: strikes = min(strikes + 2, Self.mostStrikes)
            case .unclear: break
            }
        }
        measuredTo = last
        if colours.count > 5 { colours.removeFirst(colours.count - 5) }
    }

    private enum Look { case ink(YCbCr, width: Double), notCopyable, unclear }

    /// Steps out from the pen's path on both sides, square to it.
    private func look(at i: Int, read: Reader) -> Look {
        guard let before = samples[i].before else { return .unclear }
        let at = samples[i].at
        let a = samples[max(i - 3, 0)].at, b = samples[min(i + 3, samples.count - 1)].at
        let dx = Double(b.x - a.x), dy = Double(b.y - a.y), length = hypot(dx, dy)
        let into = CGVector(dx: at.x - a.x, dy: at.y - a.y), out = CGVector(dx: b.x - at.x, dy: b.y - at.y)
        // Round a corner, "square to the path" means nothing.
        guard length > 1, into.dx * out.dx + into.dy * out.dy > 0.9 * hypot(into.dx, into.dy) * hypot(out.dx, out.dy),
              // A hairline may run between two pixels: take the fullest near it.
              let ink = [-1.0, 0, 1].compactMap({
                  Self.pixel(CGPoint(x: at.x - dy / length * $0, y: at.y + dx / length * $0), read)
              }).max(by: { $0.distance(to: before) < $1.distance(to: before) }) else { return .unclear }
        let full = ink.distance(to: before)
        // Bare where ink should be: grain, or a line the app smooths elsewhere.
        // Over ink of the brush's own colour nothing changes; that is no sign.
        guard full >= Self.inkThreshold else {
            let brush = colours.last ?? carried?.colour
            return brush.map { before.distance(to: $0) > Self.steadyThreshold } ?? false ? .notCopyable : .unclear
        }
        if isGrainy(around: i, before: before, full: full, read: read) { return .notCopyable }
        /// How far the ink is solid, and where half of it is left.
        func reach(_ sign: Double) -> (solid: Double, half: Double) {
            var d = 0.0, solid: Double?
            while d < Self.maxWidth / 2 {
                guard let p = read(Int((Double(at.x) - dy / length * d * sign).rounded()),
                                   Int((Double(at.y) + dx / length * d * sign).rounded())) else { break }
                let left = Double(p.distance(to: before)) / Double(full)
                if solid == nil, left < 0.85 { solid = d }
                if left < 0.5 { break }
                d += 0.5
            }
            return (solid ?? d, d)
        }
        let l = reach(1), r = reach(-1), width = l.half + r.half
        let fade = l.half + r.half - l.solid - r.solid
        // Wider than this brush draws: it ran into a line that was there already.
        if let known = widths.width(at: samples[i].pressure), width > known * 1.3 + 2 { return .unclear }
        // Not centred on the pen: the app draws its own, smoother path.
        if fade > max(3, width * 0.25) || abs(l.half - r.half) > max(4, width * 0.35) { return .notCopyable }
        return .ink(ink, width: max(width - 0.5, 1))
    }

    /// Paper showing through right along the pen's path, where a plain line is solid.
    private func isGrainy(around i: Int, before: YCbCr, full: Int, read: Reader) -> Bool {
        var seen = 0, bare = 0
        for k in max(i - 6, 0)..<min(i + 6, confirmed) {
            let a = samples[k].at, b = samples[k + 1].at
            let steps = min(max(Int(hypot(b.x - a.x, b.y - a.y)), 1), 12)
            for n in 0..<steps {
                let u = Double(n) / Double(steps)
                guard let p = Self.pixel(CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u), read) else { continue }
                seen += 1
                if Double(p.distance(to: before)) < Double(full) * 0.45 { bare += 1 }
            }
        }
        return seen >= 8 && bare * 8 > seen
    }

    /// What to draw now, ending at `tip` (the predicted pen position), or nil.
    func ink(at time: Double, tip: CGPoint?) -> Ink? {
        guard !samples.isEmpty, !stopsShort, strikes < Self.strikesToStop, let colour = colour(at: time) else { return nil }
        // Pen up: finish the gap, then get out of the way.
        if !drawing, time - samples[samples.count - 1].time > Self.patience { return nil }
        let settled = confirmations.last { time - $0.time >= Self.handover }?.index ?? 0
        let open = samples[settled...]
        var points = open.map(\.at)
        var sizes = open.compactMap { widths.width(at: $0.pressure) }
        guard sizes.count == points.count else { return nil }
        if drawing, let tip, let last = sizes.last {
            points.append(trusted(tip))
            sizes.append(last)
        }
        guard points.count > 1 else { return nil }
        return Ink(points: points, widths: sizes, colour: colour)
    }

    /// The prediction, shortened when the pen is turning or slowing down: that
    /// is where a straight guess shoots past the stroke.
    private func trusted(_ tip: CGPoint) -> CGPoint {
        let n = samples.count
        let last = samples[n - 1].at
        guard n >= 9 else { return last }
        let mid = samples[n - 5], old = samples[n - 9]
        let now = CGVector(dx: last.x - mid.at.x, dy: last.y - mid.at.y)
        let then = CGVector(dx: mid.at.x - old.at.x, dy: mid.at.y - old.at.y)
        let a = hypot(now.dx, now.dy), b = hypot(then.dx, then.dy)
        guard a > 0.5, b > 0.5 else { return last }
        let straight = (now.dx * then.dx + now.dy * then.dy) / (a * b)
        let steady = min(a / b, 1)
        // Slowing by a tenth per step already means a turn is a few steps off.
        let trust = min(max((straight - 0.9) / 0.1, 0), 1) * min(max((steady - 0.85) / 0.13, 0), 1)
        let ahead = hypot(tip.x - last.x, tip.y - last.y)
        // No further than the pen went in the last refresh and a half, and
        // a pen on its way up is about to end the stroke.
        let press = min(max((samples[n - 1].pressure / max(old.pressure, 0.01) - 0.7) / 0.25, 0), 1)
        let share = ahead > 0 ? trust * press * min(min(Self.furthestGuess, a * 1.5) / ahead, 1) : 0
        return CGPoint(x: last.x + (tip.x - last.x) * share, y: last.y + (tip.y - last.y) * share)
    }

    private func colour(at time: Double) -> YCbCr? {
        if colours.count >= Self.samplesToTrust {
            guard colours.allSatisfy({ a in colours.allSatisfy { a.distance(to: $0) <= Self.steadyThreshold } })
            else { return nil }
            // A resting pen makes no new ink; only a moving one goes stale.
            let waiting = confirmed + 1 < samples.count ? samples[confirmed + 1].time : time
            return time - max(lastConfirmation, waiting) < Self.patience ? colours.last : nil
        }
        guard let carried, time - startedAt < Self.patience else { return nil }
        // Ink of another colour has already shown up: the brush changed.
        return colours.allSatisfy { $0.distance(to: carried.colour) <= Self.steadyThreshold } ? carried.colour : nil
    }
}

/// How wide a brush draws for a given pressure, from the widths seen so far.
struct BrushWidth {
    private var seen: [(pressure: Double, width: Double)] = []

    mutating func add(_ width: Double, pressure: Double) {
        seen.append((pressure, width))
        if seen.count > 32 { seen.removeFirst(seen.count - 32) }
    }

    /// A straight line through the seen widths. Outside the pressures seen it
    /// follows the line only a little way.
    func width(at pressure: Double) -> Double? {
        guard !seen.isEmpty else { return nil }
        let n = Double(seen.count)
        let p = seen.reduce(0) { $0 + $1.pressure } / n, w = seen.reduce(0) { $0 + $1.width } / n
        let low = seen.map(\.pressure).min()!, high = seen.map(\.pressure).max()!
        guard high - low > 0.05 else { return w }
        let spread = seen.reduce(0) { $0 + ($1.pressure - p) * ($1.pressure - p) }
        let slope = max(seen.reduce(0) { $0 + ($1.pressure - p) * ($1.width - w) } / spread, 0)
        let at = min(max(pressure, low - 0.3), high + 0.15)
        return max(w + slope * (at - p), 1)
    }
}
