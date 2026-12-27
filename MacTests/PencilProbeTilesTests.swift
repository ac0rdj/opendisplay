import XCTest

final class PencilProbeTilesTests: XCTestCase {
    /// A 1640×2360 luma plane with the barcode for `id`, and grey chroma.
    private func picture(_ id: UInt16, width: Int, height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 235, count: width * height * 3 / 2)
        for (i, white) in PencilProbe.blocks(for: id).enumerated() {
            let r = PencilProbe.blockRect(i)
            for y in Int(r.y * Double(height))..<Int((r.y + r.height) * Double(height)) {
                for x in Int(r.x * Double(width))..<Int((r.x + r.width) * Double(width)) {
                    out[y * width + x] = white ? 235 : 16
                }
            }
        }
        return out
    }

    func testReadsAnIDThatOnlyChangedTilesCarry() throws {
        let grid = try XCTUnwrap(TileStream.Grid(width: 1640, height: 2360))
        var probe = PencilProbeTiles()
        var shown = [UInt8](repeating: 235, count: grid.width * grid.height * 3 / 2)
        for id: UInt16 in [PencilProbe.readyID, 1, 0x5AA5, 65535] {
            let next = picture(id, width: grid.width, height: grid.height)
            let update = try next.withUnsafeBytes { b in
                try shown.withUnsafeBytes { a in
                    func planes(_ p: UnsafeRawBufferPointer) -> TileStream.Planes {
                        .init(y: p.baseAddress!, yStride: grid.width,
                              c: p.baseAddress! + grid.width * grid.height, cStride: grid.width)
                    }
                    let tiles = TileStream.changedTiles(planes(a), planes(b), grid: grid)
                    XCTAssertLessThan(tiles.count, grid.count / 4)
                    return try XCTUnwrap(TileStream.decode(TileStream.payload(
                        TileStream.encode(tiles, from: planes(b), grid: grid), tiles: tiles, grid: grid,
                        captureMs: 1, sendMs: 2, refinement: false)))
                }
            }
            XCTAssertEqual(probe.apply(update), id)
            shown = next
        }
    }
}
