import XCTest

final class PresentQueueTests: XCTestCase {
    func testSkipsOnceWhenEveryBufferIsLate() {
        var queue = PresentQueue()
        let skips = (0..<30).filter { queue.shouldSkip(waited: 0.008, now: Double($0) / 60) }
        XCTAssertEqual(skips, [2])
    }

    func testTriesAgainAfterARest() {
        var queue = PresentQueue()
        let skips = (0..<70).filter { queue.shouldSkip(waited: 0.008, now: Double($0) / 60) }
        XCTAssertEqual(skips, [2, 32, 62])
    }

    func testOneLateBufferIsNotAFullQueue() {
        var queue = PresentQueue()
        for i in 0..<60 { XCTAssertFalse(queue.shouldSkip(waited: i % 3 == 0 ? 0.0002 : 0.012, now: Double(i) / 60)) }
    }
}
