import CoreGraphics
func feed(_ g: inout GhostInk, _ p: Pen, first: Bool, read: GhostInk.Reader) {
    if first { g.begin(at: p.at, time: p.time, pressure: p.pressure, read: read) } else { g.add(p.at, time: p.time, pressure: p.pressure, read: read) }
}
func widths(of ink: GhostInk.Ink) -> [Double] { ink.widths }
