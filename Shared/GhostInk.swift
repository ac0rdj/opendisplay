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
/// When the pixels do not settle on a colour (a lasso, a dragged window, a
/// pan) it draws nothing. Not thread-safe; coordinates are picture pixels.
struct GhostInk {
    typealias Reader = (_ x: Int, _ y: Int) -> YCbCr?

    struct Ink: Equatable {
        var points: [CGPoint]
        var width: Double
        var colour: YCbCr
    }

    private struct Sample {
        let at: CGPoint
        let time: Double
        /// The picture there before the ink; nil off the picture.
        let before: YCbCr?
    }

    private struct Style { var colour: YCbCr; var width: Double; var learnedAt: Double }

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
    /// The last stroke's brush is good for the start of the next one.
    static let styleLifetime = 1.5
    static let maxWidth = 160.0

    private var samples: [Sample] = []
    private var confirmed = -1
    /// When each stretch was confirmed, for the handover delay.
    private var confirmations: [(time: Double, index: Int)] = []
    private var colours: [YCbCr] = []
    private var width = 0.0
    private var carried: Style?
    private var startedAt = 0.0
    private var lastConfirmation = 0.0
    private(set) var drawing = false
    /// Pen sample to ink-in-picture, for the overlay's statistics.
    private(set) var inkDelays: [Double] = []

    mutating func begin(at point: CGPoint, time: Double, read: Reader) {
        if let style = currentStyle(at: time) { carried = style }
        samples.removeAll(keepingCapacity: true)
        confirmations.removeAll(keepingCapacity: true)
        colours.removeAll(keepingCapacity: true)
        confirmed = -1
        width = 0
        startedAt = time
        lastConfirmation = time
        drawing = true
        add(point, time: time, read: read)
    }

    mutating func add(_ point: CGPoint, time: Double, read: Reader) {
        guard drawing else { return }
        samples.append(Sample(at: point, time: time, before: read(Int(point.x), Int(point.y))))
    }

    mutating func end() { drawing = false }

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
        for i in (confirmed + 1)..<samples.count {
            let s = samples[i]
            guard let before = s.before, let now = read(Int(s.at.x), Int(s.at.y)),
                  now.distance(to: before) >= Self.inkThreshold else { continue }
            reached = i
            colours.append(now)
        }
        guard reached > confirmed else { return }
        if colours.count > 5 { colours.removeFirst(colours.count - 5) }
        inkDelays.append(time - samples[reached].time)
        confirmed = reached
        confirmations.append((time, reached))
        lastConfirmation = time
        if let measured = measureWidth(read: read) { width = width == 0 ? measured : width * 0.6 + measured * 0.4 }
    }

    /// What to draw now, ending at `tip` (the predicted pen position), or nil.
    func ink(at time: Double, tip: CGPoint?) -> Ink? {
        guard !samples.isEmpty, let style = currentStyle(at: time) else { return nil }
        // Pen up: finish the gap, then get out of the way.
        if !drawing, time - samples[samples.count - 1].time > Self.patience { return nil }
        let settled = confirmations.last { time - $0.time >= Self.handover }?.index ?? 0
        var points = samples[settled...].map(\.at)
        if drawing, let tip { points.append(tip) }
        guard points.count > 1 else { return nil }
        return Ink(points: points, width: style.width, colour: style.colour)
    }

    private func currentStyle(at time: Double) -> Style? {
        if colours.count >= Self.samplesToTrust, width > 0 {
            guard colours.allSatisfy({ a in colours.allSatisfy { a.distance(to: $0) <= Self.steadyThreshold } }),
                  let last = colours.last else { return nil }
            // A resting pen makes no new ink; only a moving one goes stale.
            let waiting = confirmed + 1 < samples.count ? samples[confirmed + 1].time : time
            guard time - max(lastConfirmation, waiting) < Self.patience else { return nil }
            return Style(colour: last, width: width, learnedAt: lastConfirmation)
        }
        guard let carried, time - carried.learnedAt < Self.styleLifetime,
              time - startedAt < Self.patience else { return nil }
        // Ink of another colour has already shown up: the brush changed.
        guard colours.allSatisfy({ $0.distance(to: carried.colour) <= Self.steadyThreshold }) else { return nil }
        return carried
    }

    /// Steps out from the ink on both sides, square to the stroke, until the
    /// colour is nearer the old background than the ink.
    private func measureWidth(read: Reader) -> Double? {
        let i = max(confirmed - 2, 1)
        guard i < samples.count, let before = samples[i].before else { return nil }
        let a = samples[i - 1].at, b = samples[i].at
        let dx = Double(b.x - a.x), dy = Double(b.y - a.y), length = hypot(dx, dy)
        guard length > 0.5, let ink = read(Int(b.x), Int(b.y)),
              ink.distance(to: before) >= Self.inkThreshold else { return nil }
        func reach(_ sign: Double) -> Double {
            var d = 1.0
            while d < Self.maxWidth / 2 {
                guard let p = read(Int(Double(b.x) - dy / length * d * sign),
                                   Int(Double(b.y) + dx / length * d * sign)),
                      p.distance(to: ink) < p.distance(to: before) else { break }
                d += 1
            }
            return d
        }
        return reach(1) + reach(-1) - 1
    }
}
