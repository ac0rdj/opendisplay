import CoreVideo
import Foundation

struct YCbCr: Equatable {
    var y: Int, cb: Int, cr: Int

    func distance(to o: YCbCr) -> Int { abs(y - o.y) + abs(cb - o.cb) + abs(cr - o.cr) }

    /// BT.709 video range to gamma-encoded RGB in 0...1.
    var rgb: (r: Double, g: Double, b: Double) {
        let l = 1.1644 * (Double(y) / 255 - 0.0627)
        let b = Double(cb) / 255 - 0.5, r = Double(cr) / 255 - 0.5
        func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
        return (clamp(l + 1.7927 * r), clamp(l - 0.2133 * b - 0.5329 * r), clamp(l + 2.1124 * b))
    }
}

/// The computer's picture as last received, readable pixel by pixel: the last
/// video frame with the tiles that came after it on top. Nothing is copied.
struct RemotePicture {
    private var base: CVPixelBuffer?
    private var patches: [Int: (bytes: Data, offset: Int)] = [:]
    private var grid: TileStream.Grid?

    mutating func setVideoFrame(_ buffer: CVPixelBuffer) {
        base = buffer
        patches.removeAll(keepingCapacity: true)
        grid = TileStream.Grid(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
    }

    mutating func apply(_ update: TileStream.Update) {
        guard update.grid == grid else { return }
        for (i, tile) in update.tiles.enumerated() { patches[tile] = (update.bytes, update.offsets[i]) }
    }

    var size: (width: Int, height: Int)? { grid.map { ($0.width, $0.height) } }

    /// Runs `body` with a pixel reader; the reader returns nil off the picture.
    func read<T>(_ body: ((_ x: Int, _ y: Int) -> YCbCr?) -> T) -> T? {
        guard let base, let grid,
              CVPixelBufferLockBaseAddress(base, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(base, .readOnly) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(base, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(base, 1) else { return nil }
        let ys = CVPixelBufferGetBytesPerRowOfPlane(base, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(base, 1)
        return body { x, y in
            guard x >= 0, y >= 0, x < grid.width, y < grid.height else { return nil }
            let index = grid.index(atX: x, y: y)
            if let patch = patches[index] {
                let r = grid.rect(index)
                let start = patch.bytes.startIndex + patch.offset
                let c = start + r.w * r.h + (y - r.y) / 2 * r.w + (x - r.x) / 2 * 2
                return YCbCr(y: Int(patch.bytes[start + (y - r.y) * r.w + x - r.x]),
                             cb: Int(patch.bytes[c]), cr: Int(patch.bytes[c + 1]))
            }
            let c = y / 2 * cs + x / 2 * 2
            return YCbCr(y: Int(luma.load(fromByteOffset: y * ys + x, as: UInt8.self)),
                         cb: Int(chroma.load(fromByteOffset: c, as: UInt8.self)),
                         cr: Int(chroma.load(fromByteOffset: c + 1, as: UInt8.self)))
        }
    }
}
