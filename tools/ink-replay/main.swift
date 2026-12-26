// Replays a real app's strokes (`-selftestRecord`) through instant ink and
// scores it against the ink the app ended up with.
//   tools/ink-replay/run.sh <recording>...
import CoreGraphics
import Foundation

struct Recording {
    enum Event {
        case pen(Double, String, CGPoint, Double)
        case tiles(Double, [(x: Int, y: Int, w: Int, h: Int, at: Int)])
    }
    var width = 0, height = 0, start = 0, events: [Event] = []
    let bytes: [UInt8]

    init(_ path: String) {
        bytes = [UInt8](FileManager.default.contents(atPath: path)!)
        var at = 0
        func line() -> [Substring] {
            let end = bytes[at...].firstIndex(of: 10)!
            defer { at = end + 1 }
            return String(decoding: bytes[at..<end], as: UTF8.self).split(separator: " ").map { Substring($0) }
        }
        let head = line()
        width = Int(head[1])!; height = Int(head[2])!; start = at
        at += width * height * 3
        while at < bytes.count {
            let f = line()
            if f[0] == "P" {
                events.append(.pen(Double(f[1])!, String(f[2]), CGPoint(x: Double(f[3])!, y: Double(f[4])!), Double(f[5])!))
            } else {
                var tiles: [(x: Int, y: Int, w: Int, h: Int, at: Int)] = []
                for _ in 0..<Int(f[2])! {
                    let r = line().map { Int($0)! }
                    tiles.append((r[0], r[1], r[2], r[3], at))
                    at += r[2] * r[3] * 3 / 2
                }
                events.append(.tiles(Double(f[1])!, tiles))
            }
        }
    }
}

struct Picture {
    var px: [UInt8]
    let w: Int, h: Int
    init(_ r: Recording) { px = Array(r.bytes[r.start..<(r.start + r.width * r.height * 3)]); w = r.width; h = r.height }
    mutating func apply(_ tiles: [(x: Int, y: Int, w: Int, h: Int, at: Int)], _ b: [UInt8]) {
        for t in tiles { for y in 0..<t.h { for x in 0..<t.w {
            let o = ((t.y + y) * w + t.x + x) * 3, c = t.at + t.w * t.h + y / 2 * t.w + x / 2 * 2
            px[o] = b[t.at + y * t.w + x]; px[o + 1] = b[c]; px[o + 2] = b[c + 1]
        } } }
    }
    func at(_ x: Int, _ y: Int) -> YCbCr? {
        guard x >= 0, y >= 0, x < w, y < h else { return nil }
        let o = (y * w + x) * 3
        return YCbCr(y: Int(px[o]), cb: Int(px[o + 1]), cr: Int(px[o + 2]))
    }
}

func percentile(_ v: [Double], _ q: Double) -> Double { v.isEmpty ? -1 : v.sorted()[min(v.count - 1, Int(Double(v.count) * q))] }

for path in CommandLine.arguments.dropFirst() {
    let r = Recording(path), first = Picture(r)
    var final = first
    for case .tiles(_, let t) in r.events { final.apply(t, r.bytes) }
    /// Ink in the end result within `reach` pixels of a point.
    func inked(_ p: CGPoint, _ reach: Int) -> Bool {
        let x = Int(p.x.rounded()), y = Int(p.y.rounded())
        for dy in -reach...reach { for dx in -reach...reach {
            if let a = final.at(x + dx, y + dy), let b = first.at(x + dx, y + dy), a.distance(to: b) >= 30 { return true }
        } }
        return false
    }
    var now = first, ghost = GhostInk(), drawing = false
    var strokes = 0, asked = 0, shown = 0, wrong = 0, lag: [Double] = []
    var waiting: [(CGPoint, Double)] = []
    var perStroke: [(Int, Int)] = [], off: [Int: Int] = [:]
    for e in r.events {
        switch e {
        case .pen(let t, let phase, let p, let pressure):
            let read: GhostInk.Reader = { now.at($0, $1) }
            switch phase {
            case "down": strokes += 1; drawing = true; perStroke.append((0, 0)); ghost.begin(at: p, time: t, pressure: pressure, read: read)
            case "move": ghost.add(p, time: t, pressure: pressure, read: read)
            default: ghost.end(); drawing = false
            }
            if phase != "up", let end = final.at(Int(p.x.rounded()), Int(p.y.rounded())),
               let was = first.at(Int(p.x.rounded()), Int(p.y.rounded())), end.distance(to: was) >= 60 { waiting.append((p, t)) }
            guard drawing else { continue }
            asked += 1; perStroke[perStroke.count - 1].0 += 1
            let ink = ghost.ink(at: t, tip: p)
            if ink != nil { shown += 1; perStroke[perStroke.count - 1].1 += 1 }
            for q in ink?.points ?? [] where !inked(q, 3) { wrong += 1; off[strokes, default: 0] = max(off[strokes] ?? 0, (4...60).first { inked(q, $0) } ?? 99); break }
        case .tiles(let t, let tiles):
            now.apply(tiles, r.bytes)
            ghost.pictureChanged(at: t) { now.at($0, $1) }
            // The app's own ink, by the colour it ends up with: never its cursor.
            waiting.removeAll { p, since in
                let x = Int(p.x.rounded()), y = Int(p.y.rounded())
                guard now.at(x, y)!.distance(to: final.at(x, y)!) < 25 else { return false }
                lag.append((t - since) * 1000); return true
            }
        }
    }
    print(String(format: "%@: %d strokes. App's own ink after p50 %.1f, p90 %.1f ms. Instant ink shown %d%%, wrong place %d of %d",
                 (path as NSString).lastPathComponent, strokes, percentile(lag, 0.5), percentile(lag, 0.9), shown * 100 / max(asked, 1), wrong, shown))
    print("   per stroke, % shown: " + perStroke.map { "\($0.1 * 100 / max($0.0, 1))" }.joined(separator: " ") + "; furthest wrong, px: \(off.sorted { $0.key < $1.key }.map { "stroke \($0.key): \($0.value)" })")
}
