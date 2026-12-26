import Compression
import Foundation

// Lossless tiles (PROTOCOL.md 6.11): the parts of the picture that changed,
// sent as raw NV12 with LZ4 instead of through the video codec. A pen stroke
// touches a few tiles, and a few tiles cost well under a millisecond where a
// full HEVC frame costs 10-20.
//
// Wire: `{"tiles":1,"cap":ms,"snd":ms,"w":W,"h":H,"r":0|1}` 0x00, then
// little-endian: u8 codec (0 raw, 1 LZ4), u8 0, u16 count, u32 raw length,
// count × u16 tile index, payload. The payload is each tile in list order,
// its luma rows and then its interleaved CbCr rows.

enum TileStream {
    /// `hello.features` entry: the receiver draws tiles over the video.
    static let helloFeature = "tiles1"
    static let tileWidth = 64
    static let tileHeight = 32
    static let maxDimension = 8192
    private static let marker = Data("{\"tiles\":1,".utf8)

    /// The tiles of a `width`×`height` 4:2:0 picture, row by row. Edge tiles
    /// are cut to the picture. Both sizes are even, as the encoders require.
    struct Grid: Equatable {
        let width: Int, height: Int
        var cols: Int { (width + tileWidth - 1) / tileWidth }
        var rows: Int { (height + tileHeight - 1) / tileHeight }
        var count: Int { cols * rows }

        init?(width: Int, height: Int) {
            guard width >= 2, height >= 2, width % 2 == 0, height % 2 == 0,
                  width <= maxDimension, height <= maxDimension else { return nil }
            self.width = width
            self.height = height
        }

        func rect(_ index: Int) -> (x: Int, y: Int, w: Int, h: Int) {
            let x = index % cols * tileWidth, y = index / cols * tileHeight
            return (x, y, min(tileWidth, width - x), min(tileHeight, height - y))
        }

        /// Luma plus half as much chroma.
        func byteCount(_ index: Int) -> Int {
            let r = rect(index)
            return r.w * r.h * 3 / 2
        }

        func index(atX x: Int, y: Int) -> Int { y / tileHeight * cols + x / tileWidth }
    }

    /// Borrowed NV12 planes.
    struct Planes {
        let y: UnsafeRawPointer, yStride: Int
        let c: UnsafeRawPointer, cStride: Int
    }

    /// Indexes of the tiles that differ, ascending. Whole rows are compared
    /// first, so an unchanged picture costs one memcmp per row.
    static func changedTiles(_ a: Planes, _ b: Planes, grid: Grid) -> [Int] {
        var changed: [Int] = []
        var hit = [Bool](repeating: false, count: grid.cols)
        func compareRow(_ pa: UnsafeRawPointer, _ pb: UnsafeRawPointer) {
            guard memcmp(pa, pb, grid.width) != 0 else { return }
            for col in 0..<grid.cols where !hit[col] {
                let x = col * tileWidth
                hit[col] = memcmp(pa + x, pb + x, min(tileWidth, grid.width - x)) != 0
            }
        }
        for row in 0..<grid.rows {
            let top = row * tileHeight, bottom = min(top + tileHeight, grid.height)
            for col in 0..<grid.cols { hit[col] = false }
            for y in top..<bottom { compareRow(a.y + y * a.yStride, b.y + y * b.yStride) }
            // A chroma row is as many bytes wide as a luma row (two half-width channels).
            for y in top / 2..<bottom / 2 { compareRow(a.c + y * a.cStride, b.c + y * b.cStride) }
            for col in 0..<grid.cols where hit[col] { changed.append(row * grid.cols + col) }
        }
        return changed
    }

    struct Encoded {
        let codec: UInt8
        let rawLength: Int
        let body: Data
    }

    /// Copies the tiles out of the picture and compresses them.
    static func encode(_ tiles: [Int], from picture: Planes, grid: Grid) -> Encoded {
        let rawLength = tiles.reduce(0) { $0 + grid.byteCount($1) }
        var raw = Data(count: rawLength)
        raw.withUnsafeMutableBytes { out in
            var at = out.baseAddress!
            for index in tiles {
                let r = grid.rect(index)
                for y in r.y..<r.y + r.h {
                    memcpy(at, picture.y + y * picture.yStride + r.x, r.w); at += r.w
                }
                for y in r.y / 2..<(r.y + r.h) / 2 {
                    memcpy(at, picture.c + y * picture.cStride + r.x, r.w); at += r.w
                }
            }
        }
        var packed = Data(count: rawLength)
        let length = packed.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, rawLength,
                                          src.bindMemory(to: UInt8.self).baseAddress!, rawLength,
                                          nil, COMPRESSION_LZ4_RAW)
            }
        }
        // 0: it did not fit, so it did not shrink.
        guard length > 0, length < rawLength else { return Encoded(codec: 0, rawLength: rawLength, body: raw) }
        packed.removeSubrange(length...)
        return Encoded(codec: 1, rawLength: rawLength, body: packed)
    }

    static func payload(_ encoded: Encoded, tiles: [Int], grid: Grid,
                        captureMs: Int64, sendMs: Int64, refinement: Bool) -> Data {
        var out = Data(("{\"tiles\":1,\"cap\":\(captureMs),\"snd\":\(sendMs),"
            + "\"w\":\(grid.width),\"h\":\(grid.height),\"r\":\(refinement ? 1 : 0)}").utf8)
        out.reserveCapacity(out.count + 9 + tiles.count * 2 + encoded.body.count)
        out.append(contentsOf: [0, encoded.codec, 0])
        out.append(littleEndian: UInt16(tiles.count))
        out.append(littleEndian: UInt32(encoded.rawLength))
        for index in tiles { out.append(littleEndian: UInt16(index)) }
        out.append(encoded.body)
        return out
    }

    /// One received message, decompressed and checked against its own grid.
    struct Update {
        let grid: Grid
        let captureMs: Double?, sendMs: Double?
        /// Sharpens what is already shown; carries no new content.
        let refinement: Bool
        let tiles: [Int]
        /// Every tile's bytes, in `tiles` order.
        let bytes: Data
        /// Where each tile starts in `bytes`.
        let offsets: [Int]
    }

    static func isTileMessage(_ data: Data) -> Bool { data.starts(with: marker) }

    /// Nil for anything malformed: every length is checked before it is used.
    static func decode(_ data: Data) -> Update? {
        guard isTileMessage(data), let end = data.prefix(512).firstIndex(of: 0),
              let head = try? JSONSerialization.jsonObject(with: data[data.startIndex..<end]) as? [String: Any],
              let w = head["w"] as? Int, let h = head["h"] as? Int, let grid = Grid(width: w, height: h)
        else { return nil }
        var at = end + 1
        func little(_ bytes: Int) -> Int? {
            guard data.endIndex - at >= bytes else { return nil }
            defer { at += bytes }
            return (0..<bytes).reduce(0) { $0 | Int(data[at + $1]) << (8 * $1) }
        }
        guard let codec = little(1), little(1) != nil, let count = little(2), let rawLength = little(4),
              count > 0, count <= grid.count, data.endIndex - at >= count * 2 else { return nil }
        var tiles: [Int] = [], offsets: [Int] = [], total = 0
        for _ in 0..<count {
            guard let index = little(2), index < grid.count else { return nil }
            tiles.append(index)
            offsets.append(total)
            total += grid.byteCount(index)
        }
        guard total == rawLength else { return nil }
        let body = data[at...]
        var bytes: Data
        switch codec {
        case 0:
            guard body.count == rawLength else { return nil }
            bytes = Data(body)
        case 1:
            bytes = Data(count: rawLength)
            let written = bytes.withUnsafeMutableBytes { dst in
                body.withUnsafeBytes { src in
                    src.isEmpty ? 0 : compression_decode_buffer(
                        dst.bindMemory(to: UInt8.self).baseAddress!, rawLength,
                        src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZ4_RAW)
                }
            }
            guard written == rawLength else { return nil }
        default:
            return nil
        }
        return Update(grid: grid, captureMs: head["cap"] as? Double, sendMs: head["snd"] as? Double,
                      refinement: head["r"] as? Int == 1, tiles: tiles, bytes: bytes, offsets: offsets)
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
