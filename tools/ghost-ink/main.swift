// Scores instant ink (Shared/GhostInk.swift) against the ink that finally
// arrives, for several brushes and strokes. No iPad, no window, no pointer.
//   tools/ghost-ink/run.sh
import CoreGraphics
import Foundation

let W = 1100, H = 800, hz = 60.0
let paper = SIMD3<Double>(235, 128, 128)

struct Brush {
    var name: String
    var ink = SIMD3<Double>(80, 90, 240)
    var size = 12.0
    /// Width at no pressure, as a share of `size`.
    var thin = 1.0
    var opacity = 1.0
    var soft = 0.0        // share of the radius that fades out
    var grain = 0.0       // share of pixels the paper texture leaves bare
    var follow = 1.0      // under 1 the app smooths the line and trails the pen
    var uneven = 0.0      // how much the paint thins out along the line
    var stalls = false    // the app now and then stops drawing for 0.2 s
    var draws = true      // false: a slider or a button, no ink at all
}

struct Pen { var at: CGPoint; var pressure: Double; var time: Double }

func stroke(_ name: String) -> [Pen] {
    func make(_ seconds: Double, _ f: (Double) -> (Double, Double, Double)) -> [Pen] {
        (0...Int(seconds * 240)).map { i in
            let t = Double(i) / 240, v = f(t / seconds)
            return Pen(at: CGPoint(x: v.0, y: v.1), pressure: v.2, time: t)
        }
    }
    switch name {
    case "curve": return make(1.2) { u in (150 + 750 * u, 400 + 200 * sin(u * 7), 0.6) }
    case "taper": return make(0.8) { u in (150 + 750 * u, 300 + 150 * sin(u * 4), 0.05 + 0.95 * sin(u * .pi)) }
    case "zigzag": return make(1.2) { u in
        let k = u * 8, leg = k - k.rounded(.down), up = Int(k) % 2 == 0
        return (150 + 90 * k, up ? 250 + 300 * leg : 550 - 300 * leg, 0.6) }
    case "scribble": return make(1.0) { u in (500 + 150 * sin(u * 30), 200 + 400 * u, 0.5 + 0.3 * sin(u * 20)) }
    case "flick": return make(0.12) { u in (300 + 260 * u, 400 - 80 * u, 1 - u * 0.9) }
    default: return make(1.0) { u in (400 + 60 * sin(u * 6), 400 + 30 * u, 0.6) }   // slow
    }
}

struct Canvas {
    var cover = [Float](repeating: 0, count: W * H)

    mutating func dab(_ c: CGPoint, radius r: Double, brush b: Brush) {
        let x0 = max(Int(c.x - r - 1), 0), x1 = min(Int(c.x + r + 1), W - 1)
        let y0 = max(Int(c.y - r - 1), 0), y1 = min(Int(c.y + r + 1), H - 1)
        guard x0 <= x1, y0 <= y1 else { return }
        for y in y0...y1 { for x in x0...x1 {
            let d = hypot(Double(x) - c.x, Double(y) - c.y)
            var a = b.soft > 0 ? min(max((r - d) / (r * b.soft), 0), 1) : min(max(r - d + 0.5, 0), 1)
            if b.uneven > 0 { a *= 1 - b.uneven * (0.5 + 0.5 * sin(Double(x) / 23) * cos(Double(y) / 31)) }
            if b.grain > 0, Double((x &* 73856093 ^ y &* 19349663) & 1023) / 1023 < b.grain { a *= 0.15 }
            cover[y * W + x] = max(cover[y * W + x], Float(a * b.opacity))
        } }
    }

    mutating func line(_ a: Pen, _ p: Pen, brush b: Brush) {
        let n = max(Int(hypot(p.at.x - a.at.x, p.at.y - a.at.y)), 1)
        for i in 0...n {
            let u = Double(i) / Double(n), q = a.pressure + (p.pressure - a.pressure) * u
            dab(CGPoint(x: a.at.x + (p.at.x - a.at.x) * u, y: a.at.y + (p.at.y - a.at.y) * u),
                radius: max(b.size * (b.thin + (1 - b.thin) * q) / 2, 0.5), brush: b)
        }
    }

    func colour(_ x: Int, _ y: Int, _ b: Brush) -> SIMD3<Double> {
        paper + (b.ink - paper) * Double(cover[y * W + x])
    }
}

struct Score { var shown = 0, frames = 0, blinks = 0, was = false; var spill: [Double] = [], gap: [Double] = [], bare: [Double] = [], wrong: [Double] = [] }

/// The app's own path: smoothing pulls it behind the pen and off its corners.
func appPath(_ pens: [Pen], _ b: Brush) -> [Pen] {
    guard b.follow < 1, var at = pens.first?.at else { return pens }
    return pens.map { p in
        at.x += (p.at.x - at.x) * b.follow; at.y += (p.at.y - at.y) * b.follow
        return Pen(at: at, pressure: p.pressure, time: p.time)
    }
}

/// Runs for 0.3 s, stands still for 0.2 s, then catches up.
func appClock(_ t: Double) -> Double {
    let beat = (t / 0.5).rounded(.down) * 0.5
    return min(t, beat + 0.3)
}

/// Draws the stroke three times in a row, as in hatching, so both a first
/// stroke and one with a known brush count.
func run(_ b: Brush, _ kind: String, delay: Double = 0.045) -> Score {
    let one = stroke(kind)
    var score = Score(), ghost = GhostInk(), remote = Canvas()
    var start = 0.0
    for round in 0..<3 {
        let shift = CGFloat(round) * 14
        let pens = one.map { Pen(at: CGPoint(x: $0.at.x + shift, y: $0.at.y + shift), pressure: $0.pressure, time: $0.time + start) }
        let real = appPath(pens, b)
        var final = remote
        if b.draws { for i in 1..<real.count { final.line(real[i - 1], real[i], brush: b) } }
        let end = pens.last!.time
        var fed = 0, inked = 1, t = start
        while t < end + 0.35 {
            let read: GhostInk.Reader = { x, y in
                guard x >= 0, y >= 0, x < W, y < H else { return nil }
                let c = remote.colour(x, y, b)
                return YCbCr(y: Int(c.x), cb: Int(c.y), cr: Int(c.z))
            }
            while fed < pens.count, pens[fed].time <= t {
                feed(&ghost, pens[fed], first: fed == 0, read: read)
                fed += 1
                if fed == pens.count { ghost.end() }
            }
            if b.draws { while inked < real.count, real[inked].time <= (b.stalls ? appClock(t) : t) - delay {
                remote.line(real[inked - 1], real[inked], brush: b); inked += 1
            } }
            ghost.pictureChanged(at: t, read: read)
            // One refresh ahead in a straight line, as UIKit predicts.
            var tip = pens[max(fed - 1, 0)].at
            if fed > 5, fed < pens.count {
                let v = pens[fed - 5].at
                tip.x += tip.x - v.x; tip.y += tip.y - v.y
            }
            grade(ghost.ink(at: t, tip: tip), pens: pens, fed: fed, real: real, final: final, remote: remote, b, &score)
            t += 1 / hz
        }
        start = end + 0.6
    }
    return score
}

func grade(_ ink: GhostInk.Ink?, pens: [Pen], fed: Int, real: [Pen], final: Canvas, remote: Canvas, _ b: Brush, _ s: inout Score) {
    s.frames += 1
    if s.was, ink == nil, fed < pens.count { s.blinks += 1 }
    s.was = ink != nil
    let pen = pens[max(fed - 1, 0)].at
    func nearest(_ hit: (Int, Int) -> Bool) -> Double {
        var best = 200.0
        for y in stride(from: max(Int(pen.y) - 200, 0), to: min(Int(pen.y) + 200, H), by: 2) {
            for x in stride(from: max(Int(pen.x) - 200, 0), to: min(Int(pen.x) + 200, W), by: 2) where hit(x, y) {
                best = min(best, hypot(Double(x) - pen.x, Double(y) - pen.y))
            }
        }
        return best
    }
    var painted = Canvas()
    if let ink {
        s.shown += 1
        let plain = Brush(name: "", size: 1)
        let widths = widths(of: ink)
        for i in 1..<ink.points.count {
            painted.line(Pen(at: ink.points[i - 1], pressure: 0, time: 0), Pen(at: ink.points[i], pressure: 0, time: 0),
                         brush: { var p = plain; p.size = (widths[i - 1] + widths[i]) / 2; return p }())
        }
        let c = SIMD3(Double(ink.colour.y), Double(ink.colour.cb), Double(ink.colour.cr))
        var bad = 0, all = 0, spill = 0.0
        for y in 0..<H { for x in 0..<W where painted.cover[y * W + x] > 0.5 {
            all += 1
            let d = final.colour(x, y, b) - c
            guard abs(d.x) + abs(d.y) + abs(d.z) > 90 else { continue }
            bad += 1
            guard bad % 5 == 1 else { continue }
            var off = 1e9
            for p in real { off = min(off, hypot(Double(x) - p.at.x, Double(y) - p.at.y) - b.size * (b.thin + (1 - b.thin) * p.pressure) / 2) }
            spill = max(spill, b.draws ? off : b.size)
        } }
        s.wrong.append(all == 0 ? 0 : Double(bad) / Double(all) * 100)
        s.spill.append(spill)
    }
    if b.draws, fed > 12, fed < pens.count {
        s.gap.append(nearest { painted.cover[$1 * W + $0] > 0.5 || remote.cover[$1 * W + $0] > 0.3 })
        s.bare.append(nearest { remote.cover[$1 * W + $0] > 0.3 })
    }
}

func p(_ v: [Double], _ q: Double) -> String {
    v.isEmpty ? "   -" : String(format: "%4.0f", v.sorted()[min(v.count - 1, Int(Double(v.count) * q))])
}

let brushes = [
    Brush(name: "pen"), Brush(name: "g-pen", size: 26, thin: 0.1), Brush(name: "marker 40%", size: 30, opacity: 0.4),
    Brush(name: "airbrush", size: 60, soft: 1), Brush(name: "pencil grain", size: 14, grain: 0.4),
    Brush(name: "stabilized", follow: 0.06), Brush(name: "big 90", size: 90), Brush(name: "hairline", size: 3),
    Brush(name: "gouache 130", size: 130, opacity: 0.85, soft: 0.15, uneven: 0.45),
    Brush(name: "gouache 40", size: 40, opacity: 0.85, soft: 0.15, uneven: 0.45),
    Brush(name: "pen, stalls", stalls: true), Brush(name: "big, stalls", size: 90, stalls: true),
    Brush(name: "no ink", draws: false)]
let strokes = ["curve", "taper", "zigzag", "scribble", "flick", "slow"]
print("px on the iPad's 2360 px picture. gap: pen to nearest ink. wrong: instant ink the real ink never covers.")
print("brush        stroke    shown  gap p50 (without)  wrong%% p50 p95  spill px p50 p95 max  blinks".replacingOccurrences(of: "%%", with: "%"))
var results = [(String, Score)](repeating: ("", Score()), count: brushes.count * strokes.count)
let lock = NSLock()
DispatchQueue.concurrentPerform(iterations: results.count) { i in
    let b = brushes[i / strokes.count], k = strokes[i % strokes.count]
    let s = run(b, k)
    lock.withLock { results[i] = (b.name.padding(toLength: 13, withPad: " ", startingAt: 0) + k.padding(toLength: 9, withPad: " ", startingAt: 0), s) }
}
for (name, s) in results {
    print(name, String(format: "%3d%%", s.shown * 100 / max(s.frames, 1)), "  ", p(s.gap, 0.5), "   ", p(s.bare, 0.5), "       ",
          p(s.wrong, 0.5), p(s.wrong, 0.95), "        ", p(s.spill, 0.5), p(s.spill, 0.95), p(s.spill, 1), "  ", s.blinks)
}
