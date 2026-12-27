import Foundation

/// Plays pan, zoom and turn back as evenly as the fingers made them.
///
/// Samples arrive in pairs, a little early or late, while the app draws at its
/// own rate. Posted on arrival, one drawn frame gets two steps and the next
/// none, and the canvas shakes. Every sample says when it happened, so a tick
/// can ask instead where the fingers were a fixed moment ago. All three come
/// from that one moment, so they stay in step. `tools/gesture` scores it.
struct GesturePlayer {
    enum Gesture: Int, CaseIterable { case pan, zoom, turn }

    /// To post now. `phase` is the wire's (PROTOCOL.md 6.1).
    struct Step: Equatable {
        var gesture: Gesture
        var phase: String
        var dx = 0.0, dy = 0.0
    }

    /// How far behind the fingers, on top of the way here.
    var delay = 0.010
    /// Past the newest sample the movement goes on at its own speed this long.
    var reach = 0.008

    private struct Sample { var time: Double, x: Double, y: Double }
    private struct Line {
        var samples: [Sample] = []
        var marks: [(time: Double, phase: String)] = []
        var x = 0.0, y = 0.0
        /// The phase its steps carry; nil while the gesture is not open.
        var open: String?
    }
    private var lines = [Line](repeating: Line(), count: Gesture.allCases.count)
    /// This clock minus the sender's, for the fastest sample seen.
    private var offset: Double?
    private var newest = -Double.infinity

    var isIdle: Bool { lines.allSatisfy { $0.samples.isEmpty && $0.marks.isEmpty && $0.open == nil } }

    /// `time` on the sender's clock, `now` on this one; both in seconds.
    mutating func add(_ gesture: Gesture, phase: String, dx: Double, dy: Double = 0, time: Double, now: Double) {
        let seen = now - time
        if let old = offset, abs(seen - old) < 1 {
            // Clocks drift apart slowly; a late sample says nothing.
            offset = min(seen, old + min(max(time - newest, 0), 1) * 0.0002)
        } else {
            offset = seen
        }
        newest = max(newest, time)
        let i = gesture.rawValue
        // Never before what is there already, whatever the clock did.
        let time = max(time, lines[i].samples.last?.time ?? time)
        if lines[i].samples.isEmpty { lines[i].samples.append(Sample(time: time - 1.0 / 120, x: lines[i].x, y: lines[i].y)) }
        let last = lines[i].samples[lines[i].samples.count - 1]
        let sample = Sample(time: time, x: last.x + dx, y: last.y + dy)
        if time > last.time { lines[i].samples.append(sample) } else { lines[i].samples[lines[i].samples.count - 1] = sample }
        if lines[i].samples.count > 64 { lines[i].samples.removeFirst(lines[i].samples.count - 64) }
        let opens = lines[i].marks.last.map { !Self.closes($0.phase) } ?? (lines[i].open != nil)
        if phase != "changed" && phase != "momentumChanged" {
            lines[i].marks.append((time, phase))
        } else if !opens {
            lines[i].marks.append((time, phase == "changed" ? "began" : "momentumBegan"))
        }
    }

    private static func closes(_ phase: String) -> Bool { ["ended", "cancelled", "momentumEnded"].contains(phase) }

    /// Everything due by `now`, in order.
    mutating func tick(now: Double) -> [Step] {
        guard let offset else { return [] }
        return play(to: now - offset - delay)
    }

    /// The rest of every gesture at once, each one closed: the sender is gone.
    mutating func finish() -> [Step] {
        for i in lines.indices {
            let opens = lines[i].marks.last.map { !Self.closes($0.phase) } ?? (lines[i].open != nil)
            guard opens else { continue }
            let phase = lines[i].marks.last?.phase ?? lines[i].open!
            lines[i].marks.append((.infinity, phase.hasPrefix("momentum") ? "momentumEnded" : "ended"))
        }
        return play(to: .infinity)
    }

    private mutating func play(to playhead: Double) -> [Step] {
        var out: [Step] = []
        for gesture in Gesture.allCases {
            let i = gesture.rawValue
            func move(to time: Double) {
                guard let open = lines[i].open else { return }
                let at = place(lines[i], at: time)
                if at.x != lines[i].x || at.y != lines[i].y {
                    out.append(Step(gesture: gesture, phase: open, dx: at.x - lines[i].x, dy: at.y - lines[i].y))
                }
                (lines[i].x, lines[i].y) = at
            }
            while let mark = lines[i].marks.first, mark.time <= playhead {
                move(to: mark.time)
                lines[i].marks.removeFirst()
                out.append(Step(gesture: gesture, phase: mark.phase))
                lines[i].open = Self.closes(mark.phase) ? nil : mark.phase.hasPrefix("momentum") ? "momentumChanged" : "changed"
            }
            move(to: playhead)
            if lines[i].open == nil, lines[i].marks.isEmpty { lines[i] = Line() }
        }
        return out
    }

    private func place(_ line: Line, at time: Double) -> (x: Double, y: Double) {
        let s = line.samples
        guard let last = s.last else { return (line.x, line.y) }
        guard s.count > 1, time > s[0].time else { return (s[0].x, s[0].y) }
        if time >= last.time {
            // Known to end there: go no further.
            guard reach > 0, !(line.marks.last.map { Self.closes($0.phase) } ?? false) else { return (last.x, last.y) }
            let from = s[max(s.count - 3, 0)], span = max(last.time - from.time, 0.004)
            // On along the movement and, if nothing more comes, back again.
            let ahead = min(time - last.time, 4 * reach)
            let share = (ahead < reach ? ahead : max(reach * (1 - (ahead - reach) / (3 * reach)), 0)) / span
            return (last.x + (last.x - from.x) * share, last.y + (last.y - from.y) * share)
        }
        let k = s.lastIndex { $0.time <= time }!
        let a = s[k], b = s[k + 1], u = (time - a.time) / (b.time - a.time)
        return (a.x + (b.x - a.x) * u, a.y + (b.y - a.y) * u)
    }
}
