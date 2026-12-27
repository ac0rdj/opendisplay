import XCTest

final class GesturePlayerTests: XCTestCase {
    /// Pairs of samples 1/120 s apart, both arriving at the later one.
    private func play(_ player: inout GesturePlayer, pairs: Int, end: Bool = true) -> [GesturePlayer.Step] {
        var out: [GesturePlayer.Step] = [], arrivals: [(at: Double, time: Double, phase: String, dx: Double)] = [(0, 0, "began", 0)]
        for i in 1...pairs * 2 { arrivals.append((Double((i + 1) / 2) / 60, Double(i) / 120, "changed", 2)) }
        if end { arrivals.append((Double(pairs) / 60 + 0.004, Double(pairs) / 60, "ended", 0)) }
        for tick in 0..<pairs * 2 + 12 {
            let now = Double(tick) / 120
            while let next = arrivals.first, next.at <= now {
                player.add(.pan, phase: next.phase, dx: next.dx, time: next.time, now: next.at)
                player.add(.zoom, phase: next.phase, dx: next.dx / 100, time: next.time, now: next.at)
                arrivals.removeFirst()
            }
            out += player.tick(now: now)
        }
        return out
    }

    func testPairsPlayBackAsEvenSteps() {
        var player = GesturePlayer()
        let pan = play(&player, pairs: 30).filter { $0.gesture == .pan && $0.phase == "changed" }
        for step in pan.dropFirst(3).dropLast(3) { XCTAssertEqual(step.dx, 2, accuracy: 0.05) }
    }

    func testTotalsAreExactAndPhasesInOrder() {
        var player = GesturePlayer()
        let steps = play(&player, pairs: 30)
        for (gesture, total) in [(GesturePlayer.Gesture.pan, 120.0), (.zoom, 1.2)] {
            let mine = steps.filter { $0.gesture == gesture }
            XCTAssertEqual(mine.reduce(0) { $0 + $1.dx }, total, accuracy: 1e-9)
            XCTAssertEqual(mine.first?.phase, "began")
            XCTAssertEqual(mine.last?.phase, "ended")
            XCTAssertEqual(mine.filter { $0.phase != "changed" }.count, 2)
        }
        XCTAssertTrue(player.isIdle)
    }

    func testAnEndThatComesInTimeStopsTheMovementThere() {
        var player = GesturePlayer(), at = 0.0
        for step in play(&player, pairs: 20) where step.gesture == .pan {
            at += step.dx
            XCTAssertLessThanOrEqual(at, 80 + 1e-9)
        }
    }

    func testSilenceSettlesOnTheLastSample() {
        var player = GesturePlayer()
        let steps = play(&player, pairs: 20, end: false) + player.tick(now: 2)
        XCTAssertEqual(steps.filter { $0.gesture == .pan }.reduce(0) { $0 + $1.dx }, 80, accuracy: 1e-9)
        XCTAssertFalse(player.isIdle)
    }

    func testFinishClosesWhatIsOpen() {
        var player = GesturePlayer()
        player.add(.pan, phase: "began", dx: 0, time: 5, now: 0)
        player.add(.pan, phase: "changed", dx: 7, time: 5.01, now: 0.01)
        let steps = player.finish()
        XCTAssertEqual(steps.reduce(0) { $0 + $1.dx }, 7, accuracy: 1e-9)
        XCTAssertEqual(steps.last?.phase, "ended")
        XCTAssertTrue(player.isIdle)
    }

    func testMomentumFollowsThePan() {
        var player = GesturePlayer(), steps: [GesturePlayer.Step] = []
        let wire = [("began", 0.0), ("changed", 5), ("ended", 0), ("momentumBegan", 4), ("momentumChanged", 2), ("momentumEnded", 0)]
        for (i, (phase, dx)) in wire.enumerated() { player.add(.pan, phase: phase, dx: dx, time: Double(i) / 60, now: Double(i) / 60) }
        for tick in 0..<30 { steps += player.tick(now: Double(tick) / 120) }
        XCTAssertEqual(steps.map(\.phase).filter { !$0.hasSuffix("hanged") }, ["began", "ended", "momentumBegan", "momentumEnded"])
        XCTAssertEqual(steps.reduce(0) { $0 + $1.dx }, 11, accuracy: 1e-9)
    }
}

final class TwoFingerFilterTests: XCTestCase {
    func testRestingFingersShakeLess() {
        var filter = TwoFingerFilter(), raw = 0.0, out = 0.0
        var last: (Double, Double)?
        for i in 0..<240 {
            let noise = i % 2 == 0 ? 0.3 : -0.3
            let x = Double(filter.filter(CGPoint(x: 100 + noise, y: 100), CGPoint(x: 300 + noise, y: 100), at: Double(i) / 120).centre.x)
            if let last, i > 20 { raw += abs(100 + noise - last.0); out += abs(x - last.1) }
            last = (100 + noise, x)
        }
        XCTAssertLessThan(out, raw / 3)
    }

    func testFastFingersAreFollowedClosely() {
        var filter = TwoFingerFilter(), pose = TwoFingerFilter.Pose(centre: .zero, distance: 0, angle: 0)
        for i in 0...60 {
            let x = Double(i) * 1000 / 120
            pose = filter.filter(CGPoint(x: x, y: 0), CGPoint(x: x + 200, y: 0), at: Double(i) / 120)
        }
        // 1000 pt/s: less than 8 ms behind.
        XCTAssertEqual(Double(pose.centre.x), 600, accuracy: 8)
        XCTAssertEqual(Double(pose.distance), 200, accuracy: 0.01)
    }

    func testAFullTurnDoesNotJump() {
        var filter = TwoFingerFilter(), last: Double?, first = 0.0
        for i in 0...240 {
            let a = Double(i) / 240 * 4 * .pi
            let angle = filter.filter(CGPoint(x: 200 - 100 * cos(a), y: 200 - 100 * sin(a)),
                                      CGPoint(x: 200 + 100 * cos(a), y: 200 + 100 * sin(a)), at: Double(i) / 120).angle
            if let last { XCTAssertLessThan(abs(angle - last), 0.2) } else { first = angle }
            last = angle
        }
        XCTAssertEqual(last! - first, 4 * .pi, accuracy: 0.3)
    }
}
