import CoreVideo
import Metal

/// The picture once lossless tiles have been laid over a video frame. The
/// frame is copied in with the first tiles after it; until then nothing is.
final class TileCanvas {
    private let device: MTLDevice
    private var luma: MTLTexture?
    private var chroma: MTLTexture?
    private var holdsFrame = false

    init(device: MTLDevice) { self.device = device }

    /// A new video frame replaces everything.
    func reset() { holdsFrame = false }

    /// Adds the copies to `cmd` and returns what to draw, or nil when the
    /// frame itself is the whole picture.
    func apply(_ updates: [TileStream.Update], over frame: (MTLTexture, MTLTexture),
               in cmd: MTLCommandBuffer) -> (MTLTexture, MTLTexture)? {
        let updates = updates.filter { $0.grid.width == frame.0.width && $0.grid.height == frame.0.height }
        if updates.isEmpty { return holdsFrame ? luma.flatMap { l in chroma.map { (l, $0) } } : nil }
        guard let canvas = textures(like: frame), let blit = cmd.makeBlitCommandEncoder() else { return nil }
        if !holdsFrame {
            blit.copy(from: frame.0, to: canvas.0)
            blit.copy(from: frame.1, to: canvas.1)
            holdsFrame = true
        }
        for update in updates {
            guard let staging = update.bytes.withUnsafeBytes({ raw in
                raw.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared) }
            }) else { continue }
            for (i, tile) in update.tiles.enumerated() {
                let r = update.grid.rect(tile), at = update.offsets[i]
                blit.copy(from: staging, sourceOffset: at, sourceBytesPerRow: r.w, sourceBytesPerImage: r.w * r.h,
                          sourceSize: MTLSize(width: r.w, height: r.h, depth: 1), to: canvas.0,
                          destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: r.x, y: r.y, z: 0))
                blit.copy(from: staging, sourceOffset: at + r.w * r.h, sourceBytesPerRow: r.w,
                          sourceBytesPerImage: r.w * r.h / 2,
                          sourceSize: MTLSize(width: r.w / 2, height: r.h / 2, depth: 1), to: canvas.1,
                          destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: r.x / 2, y: r.y / 2, z: 0))
            }
        }
        blit.endEncoding()
        return canvas
    }

    private func textures(like frame: (MTLTexture, MTLTexture)) -> (MTLTexture, MTLTexture)? {
        if let luma, let chroma, luma.width == frame.0.width, luma.height == frame.0.height { return (luma, chroma) }
        holdsFrame = false
        func make(_ like: MTLTexture) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: like.pixelFormat, width: like.width,
                                                             height: like.height, mipmapped: false)
            d.usage = .shaderRead
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        luma = make(frame.0)
        chroma = make(frame.1)
        guard let luma, let chroma else { return nil }
        return (luma, chroma)
    }
}
