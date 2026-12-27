import CoreVideo
import Foundation

/// The probe's barcode when ink arrives as lossless tiles: the middle pixel
/// of every block, kept from the last video frame and changed by each tile
/// that covers it. The receiver queue owns it.
struct PencilProbeTiles {
    private var luma = [UInt8](repeating: 235, count: PencilProbe.blockCount)

    private static func middle(_ block: Int, _ width: Int, _ height: Int) -> (x: Int, y: Int) {
        let r = PencilProbe.blockRect(block)
        return (min(Int((r.x + r.width / 2) * Double(width)), width - 1),
                min(Int((r.y + r.height / 2) * Double(height)), height - 1))
    }

    /// 8-bit bi-planar frames only: tiles go over nothing else.
    mutating func reset(to frame: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let plane = CVPixelBufferGetBaseAddressOfPlane(frame, 0) else { return }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        for block in luma.indices {
            let p = Self.middle(block, CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame))
            luma[block] = plane.load(fromByteOffset: p.y * stride + p.x, as: UInt8.self)
        }
    }

    /// The id on screen once `update` is drawn, or nil if it does not read.
    mutating func apply(_ update: TileStream.Update) -> UInt16? {
        let grid = update.grid
        for block in luma.indices {
            let p = Self.middle(block, grid.width, grid.height)
            guard let i = update.tiles.firstIndex(of: grid.index(atX: p.x, y: p.y)) else { continue }
            let r = grid.rect(update.tiles[i])
            luma[block] = update.bytes[update.bytes.startIndex + update.offsets[i] + (p.y - r.y) * r.w + p.x - r.x]
        }
        return PencilProbe.id(fromBlocks: luma.map { $0 > 126 })
    }
}
