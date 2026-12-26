import CoreMedia
import XCTest

final class EncoderClockTests: XCTestCase {
    private func ms(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 1000) }

    func testSteadyFramesKeepTheirSpacing() {
        var clock = EncoderClock()
        XCTAssertEqual(clock.tell(ms(100)), ms(100))
        XCTAssertEqual(clock.tell(ms(116)), ms(116))
        XCTAssertEqual(clock.tell(ms(133)), ms(133))
    }

    func testARestCountsAsOneShortStep() {
        var clock = EncoderClock()
        let start = clock.tell(ms(0))
        let after = clock.tell(ms(6000))
        XCTAssertEqual((after - start).seconds, 1.0 / 30, accuracy: 0.0005)
        XCTAssertEqual((clock.tell(ms(6016)) - after).seconds, 0.016, accuracy: 0.0005)
    }

    func testTimeNeverRunsBackwards() {
        var clock = EncoderClock()
        var last = clock.tell(ms(50))
        for taken in [40, 40, 45, 60] {
            let told = clock.tell(ms(Int64(taken)))
            XCTAssertGreaterThan(told, last)
            last = told
        }
    }
}
