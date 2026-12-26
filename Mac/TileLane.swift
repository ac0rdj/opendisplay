import CoreVideo
import Foundation

/// Decides, frame by frame, whether a capture goes out as lossless tiles or
/// through the video encoder, and sharpens the picture once the encoder rests.
///
/// It keeps the last picture the receiver has. Each capture is compared with
/// that one, not with the previous capture, so a skipped frame loses nothing:
/// its changes are still in the next comparison. Confined to the sender's queue.
final class TileLane {
    enum Verdict: Equatable {
        /// The receiver already shows this picture.
        case unchanged
        /// Sent as tiles.
        case sent
        /// Small enough for tiles, but a video frame or earlier tiles are
        /// still under way. Offer the newest capture again once they are out.
        case held
        /// Too much changed, or the receiver needs a video frame first.
        case video
    }

    struct Limits {
        /// Most compressed bytes one update may take: the time it holds the link.
        let updateBytes: Int
        /// Tiles per sharpening step, and the pause between steps.
        let refineTiles: Int
        let refineInterval: DispatchTimeInterval

        /// A USB 2 cable moves 192 KB in about 5 ms.
        static let cable = Limits(updateBytes: 192 << 10, refineTiles: 48, refineInterval: .milliseconds(8))
        static let network = Limits(updateBytes: 64 << 10, refineTiles: 12, refineInterval: .milliseconds(16))
    }

    static let refineDelay: DispatchTimeInterval = .milliseconds(120)
    /// Raw bytes worth trying to compress, as a multiple of the budget.
    private static let compressionHope = 12
    /// After a change that turned out too big, how many captures go straight
    /// to video. A playing video would otherwise pay for a failed attempt each frame.
    private static let backoffFrames = 12

    private let limits: Limits
    private let send: (Data) -> Void
    private var reference: CVPixelBuffer?
    private var grid: TileStream.Grid?
    /// Tiles the receiver shows as the codec left them.
    private var lossy: [Bool] = []
    private var lossyLeft = 0
    private var refineCursor = 0
    private var backoff = 0

    private(set) var updates = 0, updateTiles = 0, updateBytes = 0, refinedTiles = 0
    private(set) var workMs: [Double] = []

    init(limits: Limits, send: @escaping (Data) -> Void) {
        self.limits = limits
        self.send = send
    }

    var needsRefinement: Bool { lossyLeft > 0 }
    var refineInterval: DispatchTimeInterval { limits.refineInterval }

    /// The receiver's picture is unknown (new connection, lost frame).
    func forget() {
        reference = nil
        grid = nil
        lossyLeft = 0
        backoff = 0
    }

    /// The encoder took `buffer`: that is the receiver's next picture, lossy throughout.
    func noteVideoFrame(_ buffer: CVPixelBuffer) {
        guard Self.isNV12(buffer),
              let grid = TileStream.Grid(width: CVPixelBufferGetWidth(buffer),
                                         height: CVPixelBufferGetHeight(buffer)) else { return forget() }
        reference = buffer
        self.grid = grid
        lossy = [Bool](repeating: true, count: grid.count)
        lossyLeft = grid.count
        refineCursor = 0
    }

    func offer(_ buffer: CVPixelBuffer, linkBusy: Bool) -> Verdict {
        guard let reference, let grid, Self.isNV12(buffer),
              CVPixelBufferGetWidth(buffer) == grid.width,
              CVPixelBufferGetHeight(buffer) == grid.height else { return .video }
        if backoff > 0 { backoff -= 1; return .video }
        let started = DispatchTime.now().uptimeNanoseconds
        let verdict: Verdict = Self.withPlanes(reference) { old in
            Self.withPlanes(buffer) { new in
                let changed = TileStream.changedTiles(old, new, grid: grid)
                if changed.isEmpty { return .unchanged }
                let raw = changed.count * TileStream.tileWidth * TileStream.tileHeight * 3 / 2
                guard raw <= limits.updateBytes * Self.compressionHope else { return .video }
                if linkBusy { return .held }
                let encoded = TileStream.encode(changed, from: new, grid: grid)
                guard encoded.body.count <= limits.updateBytes else {
                    backoff = Self.backoffFrames
                    return .video
                }
                emit(encoded, tiles: changed, grid: grid, started: started, refinement: false)
                return .sent
            } ?? .video
        } ?? .video
        if verdict == .sent { self.reference = buffer }
        return verdict
    }

    /// Sends the next few tiles the codec left soft. Call only with the link idle.
    func refineStep() {
        guard lossyLeft > 0, let reference, let grid else { return }
        var batch: [Int] = []
        while refineCursor < grid.count, batch.count < limits.refineTiles {
            if lossy[refineCursor] { batch.append(refineCursor) }
            refineCursor += 1
        }
        guard !batch.isEmpty else { lossyLeft = 0; return }
        _ = Self.withPlanes(reference) { picture in
            emit(TileStream.encode(batch, from: picture, grid: grid), tiles: batch, grid: grid,
                 started: DispatchTime.now().uptimeNanoseconds, refinement: true)
        }
    }

    private func emit(_ encoded: TileStream.Encoded, tiles: [Int], grid: TileStream.Grid,
                      started: UInt64, refinement: Bool) {
        for index in tiles where lossy[index] {
            lossy[index] = false
            lossyLeft -= 1
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        send(TileStream.payload(encoded, tiles: tiles, grid: grid, captureMs: now - Int64(ms.rounded()),
                                sendMs: now, refinement: refinement))
        if refinement {
            refinedTiles += tiles.count
        } else {
            updates += 1
            updateTiles += tiles.count
            updateBytes += encoded.body.count
            workMs.append(ms)
            if workMs.count > 2000 { workMs.removeFirst(1000) }
        }
    }

    /// One line for the log since the last call, or nil when nothing was sent.
    func takeSummary() -> String? {
        guard updates > 0 || refinedTiles > 0 else { return nil }
        defer { updates = 0; updateTiles = 0; updateBytes = 0; refinedTiles = 0; workMs.removeAll(keepingCapacity: true) }
        let sorted = workMs.sorted()
        func p(_ q: Double) -> String {
            sorted.isEmpty ? "-" : String(format: "%.2f", sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))])
        }
        return "tiles: \(updates) updates, \(updateTiles) tiles, \(updateBytes >> 10) KB, "
            + "diff+pack p50 \(p(0.5)) ms p95 \(p(0.95)) ms, sharpened \(refinedTiles)"
    }

    private static func isNV12(_ buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    static func withPlanes<T>(_ buffer: CVPixelBuffer, _ body: (TileStream.Planes) -> T) -> T? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        return body(TileStream.Planes(y: y, yStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                                      c: c, cStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)))
    }
}
