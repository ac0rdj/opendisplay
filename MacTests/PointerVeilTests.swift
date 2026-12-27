import XCTest

final class PointerVeilTests: XCTestCase {
    func testAStrokeHidesThePointerUntilTheMouseMoves() {
        var veil = PointerVeil()
        XCTAssertFalse(veil.isHiding)
        veil.penTouched(at: 1)
        XCTAssertTrue(veil.isHiding)
        veil.reported(x: 0.5, y: 0.5, at: 1.1)
        veil.reported(x: 0.5, y: 0.5, at: 5)
        XCTAssertTrue(veil.isHiding, "a pointer at rest stays hidden between strokes")
        veil.reported(x: 0.52, y: 0.5, at: 5.1)
        XCTAssertFalse(veil.isHiding)
    }

    func testReportsTrailingThePenDoNotShowIt() {
        var veil = PointerVeil()
        veil.penTouched(at: 1)
        for step in 1...20 { veil.reported(x: Double(step) / 20, y: 0.5, at: 1 + Double(step) * 0.02) }
        XCTAssertTrue(veil.isHiding)
    }

    func testFirstReportAfterALongQuietIsARestingPlace() {
        var veil = PointerVeil()
        veil.penTouched(at: 1)
        veil.reported(x: 0.9, y: 0.9, at: 10)
        XCTAssertTrue(veil.isHiding)
    }

    func testFingersBetweenStrokesKeepItHidden() {
        var veil = PointerVeil()
        veil.penTouched(at: 1)
        veil.reported(x: 0.2, y: 0.2, at: 1.1)
        veil.noteTouch(at: 3)
        veil.reported(x: 0.7, y: 0.7, at: 3.05)
        veil.reported(x: 0.7, y: 0.7, at: 4)
        XCTAssertTrue(veil.isHiding)
    }

    func testFingersAloneNeverHideIt() {
        var veil = PointerVeil()
        veil.noteTouch(at: 1)
        XCTAssertFalse(veil.isHiding)
    }

    func testHoverShowsIt() {
        var veil = PointerVeil()
        veil.penTouched(at: 1)
        veil.penHovered()
        XCTAssertFalse(veil.isHiding)
    }
}
