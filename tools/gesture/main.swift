// Scores how evenly a two-finger pan, zoom and turn reaches the app, against
// the movement the fingers really made. No iPad, no window, no pointer.
//   tools/gesture/run.sh [locked] [all] [fractions]
// locked: ticks follow the display, as the app does. all: other delays too.
// fractions: as if macOS could scroll by less than a point.
// lag: how far the canvas trails the fingers. shake: how much each drawn
// frame's step differs from the fingers' own step, for a point 400 pt from
// the fingers, in points.
import CoreGraphics
import Foundation

struct Dice: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s ^ (s >> 29) }
    mutating func normal() -> Double {
        sqrt(-2 * log(Double.random(in: 1e-9..<1, using: &self))) * cos(2 * .pi * Double.random(in: 0..<1, using: &self))
    }
}

/// centre, log distance, angle at a time
func motion(_ kind: String, _ t: Double) -> (Double, Double, Double, Double) {
    switch kind {
    case "rest": return (300, 300, log(200), 0.5)
    case "slow": return (300 + 40 * t, 300 + 20 * t, log(200) + 0.05 * t, 0.5 + 0.04 * t)
    case "steady": return (100 + 350 * t, 300 + 120 * t, log(200) + 0.3 * t, 0.5 + 0.5 * t)
    case "sway": return (400 + 150 * sin(t * 5), 300 + 80 * sin(t * 4), log(200) + 0.3 * sin(t * 4.5), 0.5 + 0.5 * sin(t * 5.5))
    default: let k = min(t.truncatingRemainder(dividingBy: 1), 0.4) / 0.4, u = floor(t) + k * k * (3 - 2 * k)   // go and stop
        return (100 + 200 * u, 300, log(200) + 0.2 * u, 0.5 + 0.3 * u)
    }
}

let locked = CommandLine.arguments.contains("locked")
let fractions = CommandLine.arguments.contains("fractions")
enum Way: String, CaseIterable { case before, filterOnly, playerOnly, both }

func run(_ way: Way, _ kind: String, delay: Double, reach: Double, seed: UInt64) -> (lag: Double, shake: Double, zoomShake: Double) {
    var dice = Dice(s: seed), filter = TwoFingerFilter(), player = GesturePlayer()
    player.delay = delay; player.reach = reach
    let length = 4.0, filtered = way == .filterOnly || way == .both, plays = way == .playerOnly || way == .both
    // What the iPad sends: x, y, log distance, angle; per screen refresh.
    var sent: [(arrives: Double, time: Double, v: [Double])] = [], n = 0
    while Double(n) / 60 < length {
        let event = Double(n) / 60
        var batch: [(Double, [Double])] = []
        for half in 0..<2 {
            let t = event + Double(half - 1) / 120, m = motion(kind, t)
            let d = exp(m.2) / 2, dx = cos(m.3) * d, dy = sin(m.3) * d
            func noisy(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x + dice.normal() * 0.25, y: y + dice.normal() * 0.25) }
            let a = noisy(m.0 - dx, m.1 - dy), b = noisy(m.0 + dx, m.1 + dy)
            let p = filtered ? filter.filter(a, b, at: t) : TwoFingerFilter.Pose(centre: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2),
                                                                                  distance: hypot(b.x - a.x, b.y - a.y), angle: atan2(b.y - a.y, b.x - a.x))
            batch.append((t, [p.centre.x, p.centre.y, log(p.distance), p.angle]))
        }
        if !plays { batch.removeFirst() }
        let late = 0.004 - log(Double.random(in: 1e-6..<1, using: &dice)) * 0.0012 + (Int.random(in: 0..<25, using: &dice) == 0 ? 0.006 : 0)
        for (t, v) in batch { sent.append((event + late, t, v)) }
        n += 1
    }
    var smooth = ScrollSmoother(timeConstant: 0.006), app = sent[0].v, last = sent[0].v, next = 1
    _ = smooth.receive(phase: "began", dx: 0, dy: 0)
    var carry = [0.0, 0.0], drawn: [(Double, [Double])] = []
    var tick = 0.003, frame = Double.random(in: 0..<0.016, using: &dice)
    var lockTick = frame + 0.004
    if locked, plays { tick = lockTick; lockTick += 1 / 119.9 }
    while frame < length - 0.1 {
        let now = min(tick, frame, next < sent.count ? sent[next].arrives : .infinity)
        if next < sent.count, sent[next].arrives == now {
            let s = sent[next]; next += 1
            let d = zip(s.v, last).map { $0 - $1 }; last = s.v
            if plays {
                player.add(.pan, phase: "changed", dx: d[0], dy: d[1], time: s.time, now: now)
                player.add(.zoom, phase: "changed", dx: d[2], time: s.time, now: now)
                player.add(.turn, phase: "changed", dx: d[3], time: s.time, now: now)
            } else {
                _ = smooth.receive(phase: "changed", dx: d[0], dy: d[1])
                app[2] += d[2]; app[3] += d[3]
            }
        } else if tick == now {
            tick += 1 / 120.0 + dice.normal() * 0.0002
            if locked, plays { tick = lockTick + dice.normal() * 0.0002; lockTick += 1 / 119.9 }
            if plays {
                for step in player.tick(now: now) {
                    switch step.gesture {
                    case .zoom: app[2] += step.dx
                    case .turn: app[3] += step.dx
                    case .pan:
                        for (k, d) in [step.dx, step.dy].enumerated() {
                            carry[k] += d
                            let whole = fractions ? carry[k] : carry[k].rounded()
                            carry[k] -= whole; app[k] += whole
                        }
                    }
                }
            } else { for e in smooth.tick(dt: 1 / 120.0) { app[0] += Double(e.dx); app[1] += Double(e.dy) } }
        } else {
            drawn.append((now, app)); frame += 1 / 59.95
        }
    }
    drawn.removeFirst(12)
    func ideal(_ t: Double) -> [Double] { let m = motion(kind, t); return [m.0, m.1, m.2, m.3] }
    var lag = 0.0, best = Double.infinity
    for ms in stride(from: 0.0, through: 60, by: 1) {
        let e = drawn.reduce(0) { r, f in let i = ideal(f.0 - ms / 1000); return r + pow(f.1[0] - i[0], 2) + pow(f.1[1] - i[1], 2) + pow((f.1[3] - i[3]) * 400, 2) }
        if e < best { best = e; lag = ms }
    }
    // A point 400 pt from the fingers, as the app draws it.
    var pan: [Double] = [], far: [Double] = []
    for i in 1..<drawn.count {
        let a = drawn[i - 1], b = drawn[i], p = ideal(a.0 - lag / 1000), q = ideal(b.0 - lag / 1000)
        pan.append(hypot(b.1[0] - a.1[0] - q[0] + p[0], b.1[1] - a.1[1] - q[1] + p[1]))
        far.append(hypot((b.1[2] - a.1[2] - q[2] + p[2]) * 400, (b.1[3] - a.1[3] - q[3] + p[3]) * 400))
    }
    func rms(_ v: [Double]) -> Double { sqrt(v.reduce(0) { $0 + $1 * $1 } / Double(v.count)) }
    return (lag, rms(pan), rms(far))
}

print("lag ms / shake of pan pt / shake of zoom and turn pt")
let settings: [(Double, Double)] = CommandLine.arguments.contains("all") ? [(0.004, 0.008), (0.008, 0.008), (0.010, 0.008), (0.012, 0.006), (0.014, 0.004), (0.020, 0)] : [(GesturePlayer().delay, GesturePlayer().reach)]
for way in Way.allCases { for (delay, reach) in way == .before || way == .filterOnly ? [settings[0]] : settings {
    var line = (way.rawValue + (way == .both || way == .playerOnly ? " \(Int(delay * 1000))+\(Int(reach * 1000))" : "")).padding(toLength: 18, withPad: " ", startingAt: 0)
    for kind in ["rest", "slow", "steady", "sway", "stops"] {
        let r = (0..<6).map { run(way, kind, delay: delay, reach: reach, seed: UInt64($0 + 7)) }
        line += kind + String(format: " %2.0f/%.2f/%.2f  ", r.reduce(0) { $0 + $1.lag } / 6, r.reduce(0) { $0 + $1.shake } / 6, r.reduce(0) { $0 + $1.zoomShake } / 6)
    }
    print(line)
} }
