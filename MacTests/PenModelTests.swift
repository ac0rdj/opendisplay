import XCTest

final class PenModelTests: XCTestCase {
    private let paper = YCbCr(y: 235, cb: 128, cr: 128), red = YCbCr(y: 80, cb: 90, cr: 240)

    /// A pen moving right at 4 px per 4 ms while the picture trails by `delay`.
    private func draw(delay: Double, ink: (Int) -> YCbCr, halfWidth: Int = 3, steps: Int = 60)
        -> (ghost: GhostInk, now: Double, tipX: Double) {
        var g = GhostInk(), inkTo = -1000, now = 0.0
        let read: GhostInk.Reader = { [paper] x, y in
            x >= 100 && x <= inkTo && abs(y - 50) <= halfWidth ? ink(x) : paper
        }
        for i in 0..<steps {
            now = Double(i) * 0.004
            let p = CGPoint(x: 100 + i * 4, y: 50)
            if i == 0 { g.begin(at: p, time: now, read: read) } else { g.add(p, time: now, read: read) }
            inkTo = 100 + Int((now - delay) / 0.004) * 4
            g.pictureChanged(at: now, read: read)
        }
        return (g, now, Double(100 + (steps - 1) * 4))
    }

    func testJoiningStartsFromWhereTheFingersAre() {
        var gate = GestureGate(threshold: 0.05)
        XCTAssertEqual(gate.update(0.02), .waiting)
        XCTAssertTrue(gate.join(at: 0.02))
        XCTAssertFalse(gate.join(at: 0.03), "already open")
        guard case .changed(let step) = gate.update(0.03) else { return XCTFail("still waiting") }
        XCTAssertEqual(step, 0.01, accuracy: 1e-9, "no jump")
        XCTAssertTrue(gate.close())
    }

    func testFillsTheGapInTheBrushesOwnColourAndWidth() throws {
        var (g, now, tip) = draw(delay: 0.04, ink: { _ in self.red })
        let ink = try XCTUnwrap(g.ink(at: now, tip: CGPoint(x: tip + 6, y: 50)))
        XCTAssertEqual(ink.colour, red)
        for w in ink.widths { XCTAssertEqual(w, 7, accuracy: 1.5) }
        XCTAssertEqual(ink.points.last?.x, tip + 6)
        // Reaches back under ink that is already there, so no gap shows.
        XCTAssertLessThan(Double(ink.points[0].x), tip - 0.04 / 0.004 * 4)
    }

    func testDelaysAreMeasuredFromPenToPicture() {
        var (g, _, _) = draw(delay: 0.04, ink: { _ in self.red })
        let d = g.takeInkDelays().sorted()
        XCTAssertEqual(d[d.count / 2], 0.04, accuracy: 0.005)
    }

    func testDrawsNothingWithoutASteadyColour() {
        // A dragged window or a photo under a pan.
        var (g, now, tip) = draw(delay: 0.04, ink: { YCbCr(y: ($0 * 37) % 200 + 16, cb: ($0 * 11) % 200, cr: 128) })
        XCTAssertNil(g.ink(at: now, tip: CGPoint(x: tip, y: 50)))
    }

    func testDrawsNothingWhenNoInkEverComes() {
        var (g, now, tip) = draw(delay: 100, ink: { _ in self.red })
        XCTAssertNil(g.ink(at: now, tip: CGPoint(x: tip, y: 50)))
    }

    func testLeavesAfterTheStroke() {
        var (g, now, _) = draw(delay: 0.04, ink: { _ in self.red })
        g.end()
        XCTAssertNotNil(g.ink(at: now + 0.02, tip: nil))
        XCTAssertNil(g.ink(at: now + 0.3, tip: nil))
    }

    func testDrawsNothingForAWideBrush() {
        var (g, now, tip) = draw(delay: 0.04, ink: { _ in self.red }, halfWidth: 40, steps: 120)
        XCTAssertNil(g.ink(at: now, tip: CGPoint(x: tip, y: 50)))
    }

    func testOnceTakenBackItStaysAwayForTheStroke() {
        var (g, now, tip) = draw(delay: 0.04, ink: { _ in self.red })
        let read: GhostInk.Reader = { x, _ in Double(x) <= tip ? self.red : self.paper }
        XCTAssertNotNil(g.ink(at: now, tip: nil))
        g.add(CGPoint(x: tip + 4, y: 50), time: now + 0.004, read: { _, _ in self.paper })
        XCTAssertNotNil(g.ink(at: now + 0.2, tip: nil), "the app only fell behind")
        XCTAssertNil(g.ink(at: now + 0.6, tip: nil))
        g.pictureChanged(at: now + 0.61, read: read)
        g.add(CGPoint(x: tip + 8, y: 50), time: now + 0.61, read: { _, _ in self.paper })
        XCTAssertNil(g.ink(at: now + 0.62, tip: nil), "no coming and going")
    }

    func testDrawsNothingForAGrainyBrush() {
        var (g, now, tip) = draw(delay: 0.04, ink: { $0 % 3 == 0 ? self.paper : self.red })
        XCTAssertNil(g.ink(at: now, tip: CGPoint(x: tip, y: 50)))
    }

    func testAGuessDoesNotShootPastATurn() throws {
        var g = GhostInk(), inkTo = -1000
        let read: GhostInk.Reader = { [paper, red] x, y in x >= 100 && x <= inkTo && abs(y - 50) <= 3 ? red : paper }
        for i in 0..<60 {
            // Right, then slowing to a stop as before a turn.
            let x = i < 50 ? 100 + i * 4 : 300 + (i - 50) / 2
            let p = CGPoint(x: x, y: 50), now = Double(i) * 0.004
            if i == 0 { g.begin(at: p, time: now, read: read) } else { g.add(p, time: now, read: read) }
            inkTo = min(100 + (i - 10) * 4, x)
            g.pictureChanged(at: now, read: read)
        }
        let ink = try XCTUnwrap(g.ink(at: 59 * 0.004, tip: CGPoint(x: 340, y: 50)))
        XCTAssertLessThan(try XCTUnwrap(ink.points.last).x, 310)
    }

    /// Clip Studio's crosshair: four dashes and a dot that move with the pen.
    private func drawUnderACrosshair(inkOffset: Int, inks: Bool) -> (ghost: GhostInk, now: Double, tip: CGPoint) {
        let grey = YCbCr(y: 60, cb: 128, cr: 128)
        var g = GhostInk(), inkTo = -1000, cursor = -1000, now = 0.0
        let read: GhostInk.Reader = { [paper, red] x, y in
            let dx = abs(x - cursor), dy = abs(y - 50)
            if (dy <= 1 && (11...20).contains(dx)) || (dx <= 1 && (11...20).contains(dy)) || dx + dy == 0 { return grey }
            return inks && x >= 100 && x <= inkTo && abs(y - 50 - inkOffset) <= 1 ? red : paper
        }
        for i in 0..<120 {
            now = Double(i) * 0.004
            let p = CGPoint(x: 100 + i * 3, y: 50)
            if i == 0 { g.begin(at: p, time: now, read: read) } else { g.add(p, time: now, read: read) }
            if i % 4 == 0 {
                cursor = 100 + (i - 5) * 3
                inkTo = 100 + (i - 13) * 3
                g.pictureChanged(at: now, read: read)
            }
        }
        return (g, now, CGPoint(x: 100 + 119 * 3, y: 50))
    }

    func testTheAppsCursorIsNotInk() {
        var (g, now, tip) = drawUnderACrosshair(inkOffset: 0, inks: false)
        XCTAssertNil(g.ink(at: now, tip: tip))
        XCTAssertEqual(g.takeInkDelays(), [])
    }

    func testInkIsFoundUnderTheAppsCursor() throws {
        // The second as smoothing leaves it: a little beside the pen's path.
        for offset in [0, 2] {
            var (g, now, tip) = drawUnderACrosshair(inkOffset: offset, inks: true)
            XCTAssertEqual(try XCTUnwrap(g.ink(at: now, tip: tip)).colour, red, "offset \(offset)")
            let d = g.takeInkDelays().sorted()
            XCTAssertEqual(d[d.count / 2], 0.052, accuracy: 0.006, "offset \(offset)")
        }
    }

    func testWidthFollowsPressure() throws {
        var w = BrushWidth()
        XCTAssertNil(w.width(at: 0.5))
        for i in 0...20 { let p = 0.2 + Double(i) * 0.02; w.add(2 + 20 * p, pressure: p) }
        XCTAssertEqual(try XCTUnwrap(w.width(at: 0.4)), 10, accuracy: 0.1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(w.width(at: 0)), 1)
    }

    func testPressureCurve() {
        let c = PenCurve(firmness: PenCurve.defaultFirmness, threshold: 0)
        XCTAssertEqual(c.pressure(0), 0)
        XCTAssertEqual(c.pressure(1), 1)
        // UIKit calls 1.0 of ~4.17 an average touch.
        XCTAssertEqual(c.pressure(0.24), 0.45, accuracy: 0.06)
        var last = -1.0
        for i in 0...100 { let p = c.pressure(Double(i) / 100); XCTAssertGreaterThanOrEqual(p, last); last = p }
        XCTAssertEqual(PenCurve(firmness: 0.5, threshold: 0.05).pressure(0.04), 0)
        XCTAssertEqual(PenCurve.perpendicular(force: 0.5, altitude: .pi / 2), 0.5, accuracy: 1e-9)
        XCTAssertEqual(PenCurve.perpendicular(force: 0.5, altitude: 0.1), 0.5 * 2.0.squareRoot(), accuracy: 1e-6)
    }

    func testGateIgnoresWobbleAndDoesNotJump() {
        var g = GestureGate(threshold: 0.1)
        XCTAssertEqual(g.update(0.05), .waiting)
        XCTAssertFalse(g.close())
        XCTAssertEqual(g.update(0.12), .began)
        XCTAssertEqual(g.update(0.15), .changed(0.15 - 0.1))   // only the threshold is lost
        XCTAssertTrue(g.close())
        XCTAssertEqual(g.update(-0.05), .waiting)
    }

    func testHeldActions() {
        var h = HeldActions()
        XCTAssertTrue(h.press(.shift)); XCTAssertFalse(h.press(.shift))
        XCTAssertTrue(h.press(.pan)); XCTAssertTrue(h.press(.option))
        XCTAssertEqual(h.flags, [.maskShift, .maskAlternate])   // Space is no modifier
        XCTAssertTrue(h.release(.shift)); XCTAssertFalse(h.release(.shift))
        for a in HostAction.allCases where a != .rightClick { XCTAssertNotNil(HostActionKeys.stroke(for: a), "\(a)") }
    }

    func testBlenderGetsItsOwnGesturesAndKeys() {
        let blender = AppProfile.of("org.blenderfoundation.blender")
        XCTAssertTrue(blender.panHoldsShift); XCTAssertTrue(blender.ignoresTurn)
        XCTAssertNil(blender.stroke(for: .pan))   // Space would play the timeline
        XCTAssertEqual(blender.stroke(for: .undo), HostActionKeys.stroke(for: .undo))
        XCTAssertEqual(HostActionKeys.modifiers(in: [.maskCommand, .maskShift]).map(\.key), [56, 55])
        for a in blender.strip ?? [] { XCTAssertNotNil(blender.stroke(for: a), "\(a)") }
        let other = AppProfile.of("jp.co.celsys.CLIPSTUDIOPAINT")
        XCTAssertFalse(other.panHoldsShift); XCTAssertNil(other.strip)
        XCTAssertEqual(other.stroke(for: .pan), HostActionKeys.stroke(for: .pan))
    }

    func testAFlippedPanIsSentTheOtherWay() {
        var axis = ScrollDirectionGuard.Axis()
        axis.observe(posted: 1, arrived: -8)       // a utility reversed it
        XCTAssertEqual(axis.corrected(5), -5)
        axis.observe(posted: -1, arrived: 5)       // still reversing the corrected one
        XCTAssertEqual(axis.corrected(5), -5)
        axis.observe(posted: -1, arrived: -5)      // the utility was quit
        XCTAssertEqual(axis.corrected(5), 5)
        for (dx, dy) in [(3, -4), (0, 9), (-1, 0)] as [(Int32, Int32)] {
            let sent = ScrollDirectionGuard.posted(in: ScrollDirectionGuard.tag(dx: dx, dy: dy))
            XCTAssertEqual(sent?.dx, Int64(dx.signum())); XCTAssertEqual(sent?.dy, Int64(dy.signum()))
        }
        XCTAssertNil(ScrollDirectionGuard.posted(in: 0))
    }
}
