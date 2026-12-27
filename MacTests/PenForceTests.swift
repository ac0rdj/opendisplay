import XCTest

final class PenForceTests: XCTestCase {
    /// 240 samples a second, every one marked as an estimate, as a real
    /// Pencil sends them.
    private func stroke(_ force: (Double) -> Double, estimated: Bool = true, reading: Double? = nil) -> [Double] {
        var pen = PenForce()
        return (0..<120).map { i in
            let t = Double(i) / 240
            if let reading, t >= reading { pen.readingArrived(at: t) }
            return pen.pressure(force(t), force: force(t), estimated: estimated, at: t)
        }
    }

    func testAStrokeOfEstimatesIsNotHeldLight() {
        let out = stroke { min(0.2 + $0 * 2, 0.9) }
        XCTAssertLessThanOrEqual(out[0], PenForce.start)
        for i in 16..<120 { XCTAssertEqual(out[i], min(0.2 + Double(i) / 120, 0.9), accuracy: 1e-9, "sample \(i)") }
    }

    func testAForceThatNeverChangesIsBelievedToo() {
        let out = stroke { _ in 0.6 }
        XCTAssertEqual(out[5], PenForce.start)
        XCTAssertEqual(out[14], 0.6)
        XCTAssertEqual(out[119], 0.6)
    }

    func testTheFirstReadingEndsTheWait() {
        let out = stroke({ _ in 0.6 }, reading: 0.008)
        XCTAssertGreaterThan(out[5], PenForce.start)
        XCTAssertEqual(out[10], 0.6)
    }

    func testTheStartSwellsWithoutAJump() {
        let out = stroke { _ in 1 }
        for (a, b) in zip(out, out.dropFirst()) { XCTAssertLessThan(b - a, 0.2) }
    }

    func testRealForceIsUsedAtOnce() {
        XCTAssertEqual(stroke({ _ in 0.7 }, estimated: false)[0], 0.7)
    }
}
