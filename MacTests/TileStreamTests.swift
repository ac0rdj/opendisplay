import CoreVideo
import XCTest

final class TileStreamTests: XCTestCase {
    /// An NV12 buffer with a stepped background, as an app window would have.
    static func picture(_ w: Int, _ h: Int) -> CVPixelBuffer {
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &out)
        let b = out!
        edit(b) { y, ys, c, cs in
            for row in 0..<h { for x in 0..<w { y[row * ys + x] = UInt8(40 + (row / 90 + x / 200) % 150) } }
            for row in 0..<h / 2 { for x in 0..<w { c[row * cs + x] = 128 } }
        }
        return b
    }

    static func edit(_ b: CVPixelBuffer, _ body: (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt8>, Int) -> Void) {
        CVPixelBufferLockBaseAddress(b, [])
        body(CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(b, 0),
             CVPixelBufferGetBaseAddressOfPlane(b, 1)!.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(b, 1))
        CVPixelBufferUnlockBaseAddress(b, [])
    }

    static func copy(_ b: CVPixelBuffer) -> CVPixelBuffer {
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), out = picture(w, h)
        TileLane.withPlanes(b) { p in
            edit(out) { y, ys, c, cs in
                for r in 0..<h { memcpy(y + r * ys, p.y + r * p.yStride, w) }
                for r in 0..<h / 2 { memcpy(c + r * cs, p.c + r * p.cStride, w) }
            }
        }
        return out
    }

    static func dot(_ b: CVPixelBuffer, x: Int, y: Int, radius r: Int, luma: UInt8 = 20, noise: Bool = false) {
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        edit(b) { p, ys, c, cs in
            for row in max(0, y - r)...min(h - 1, y + r) {
                for x in max(0, x - r)...min(w - 1, x + r) {
                    p[row * ys + x] = noise ? UInt8.random(in: 16...235) : luma
                    c[row / 2 * cs + x] = 90
                }
            }
        }
    }

    /// Plays messages the way the iPad does and reads the result back.
    private func shown(_ base: CVPixelBuffer, _ messages: [Data]) -> RemotePicture {
        var p = RemotePicture()
        p.setVideoFrame(base)
        for m in messages { p.apply(TileStream.decode(m)!) }
        return p
    }

    private func assertSame(_ p: RemotePicture, _ b: CVPixelBuffer, line: UInt = #line) {
        var q = RemotePicture(); q.setVideoFrame(b)
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        let wrong = p.read { a in q.read { e in
            stride(from: 0, to: w * h, by: 7).filter { a($0 % w, $0 / w) != e($0 % w, $0 / w) }.count
        }! }!
        XCTAssertEqual(wrong, 0, "pixels differ", line: line)
    }

    func testStrokesArriveExactlyIncludingAtOddEdges() {
        // 1180x820 is not a whole number of tiles either way.
        let base = Self.picture(1180, 820)
        var sent: [Data] = []
        let lane = TileLane(limits: .cable) { sent.append($0) }
        lane.noteVideoFrame(base)
        var now = base
        for (x, y) in [(5, 5), (600, 400), (1179, 819), (63, 32), (640, 410)] {
            now = Self.copy(now)
            Self.dot(now, x: x, y: y, radius: 6)
            XCTAssertEqual(lane.offer(now, linkBusy: false), .sent)
        }
        assertSame(shown(base, sent), now)
        XCTAssertEqual(lane.offer(now, linkBusy: false), .unchanged)
    }

    func testAHeldFrameLosesNothing() {
        let base = Self.picture(1180, 820)
        var sent: [Data] = []
        let lane = TileLane(limits: .cable) { sent.append($0) }
        lane.noteVideoFrame(base)
        let one = Self.copy(base); Self.dot(one, x: 100, y: 100, radius: 5)
        XCTAssertEqual(lane.offer(one, linkBusy: true), .held)
        let two = Self.copy(one); Self.dot(two, x: 900, y: 700, radius: 5)
        XCTAssertEqual(lane.offer(two, linkBusy: false), .sent)
        assertSame(shown(base, sent), two)
    }

    func testBigOrUnknownChangesGoToVideo() {
        let base = Self.picture(1180, 820)
        let lane = TileLane(limits: .cable) { _ in XCTFail("nothing should be sent") }
        XCTAssertEqual(lane.offer(base, linkBusy: false), .video, "no picture there yet")
        lane.noteVideoFrame(base)
        let noisy = Self.copy(base); Self.dot(noisy, x: 590, y: 410, radius: 400, noise: true)
        XCTAssertEqual(lane.offer(noisy, linkBusy: false), .video)
        lane.noteVideoFrame(noisy)
        XCTAssertEqual(lane.offer(Self.picture(640, 480), linkBusy: false), .video, "size changed")
        lane.forget()
        XCTAssertEqual(lane.offer(noisy, linkBusy: false), .video)
    }

    func testSharpeningReplacesEveryTileOnce() {
        let base = Self.picture(1180, 820)
        let blurred = Self.copy(base); Self.dot(blurred, x: 500, y: 400, radius: 300, luma: 99)
        var sent: [Data] = []
        let lane = TileLane(limits: .cable) { sent.append($0) }
        lane.noteVideoFrame(base)
        var steps = 0
        while lane.needsRefinement, steps < 1000 { lane.refineStep(); steps += 1 }
        assertSame(shown(blurred, sent), base)   // whatever the codec showed
        let tiles = sent.flatMap { TileStream.decode($0)!.tiles }
        XCTAssertEqual(tiles.sorted(), Array(0..<TileStream.Grid(width: 1180, height: 820)!.count))
    }

    func testDamagedMessagesAreRefused() {
        let base = Self.picture(640, 480), next = Self.copy(base)
        Self.dot(next, x: 200, y: 200, radius: 40, noise: true)
        var sent: [Data] = []
        let lane = TileLane(limits: .cable) { sent.append($0) }
        lane.noteVideoFrame(base)
        XCTAssertEqual(lane.offer(next, linkBusy: false), .sent)
        let good = sent[0]
        XCTAssertNotNil(TileStream.decode(good))
        for cut in stride(from: 0, to: good.count, by: 37) { XCTAssertNil(TileStream.decode(good.prefix(cut))) }
        let zero = good.firstIndex(of: 0)!
        for _ in 0..<500 {   // must never crash, whatever comes back
            var bad = good
            bad[Int.random(in: zero..<min(zero + 60, good.count))] = UInt8.random(in: 0...255)
            _ = TileStream.decode(bad)
        }
    }
}
