use super::*;

fn picture(w: usize, h: usize) -> Vec<u8> {
    let luma = (0..w * h).map(|i| (40 + (i / w / 90 + i % w / 200) % 150) as u8);
    luma.chain((0..w * h / 2).map(|_| 128)).collect()
}

/// PROTOCOL.md §6.11, written out by hand: a 66x2 picture is two tiles, and
/// the second (2x2 px: four luma bytes, one CbCr pair) is too small to shrink.
#[test]
fn a_raw_message_matches_the_specified_bytes() {
    let grid = Grid::new(66, 2).unwrap();
    let mut p = vec![0; 66 * 3];
    (p[64], p[65], p[130], p[131]) = (1, 2, 3, 4);
    (p[196], p[197]) = (5, 6);
    let planes = Planes::packed(&p, grid);
    let got = payload(&encode(&[1], planes, grid), &[1], grid, 1000, 1002, false);
    let want = [
        &b"{\"tiles\":1,\"cap\":1000,\"snd\":1002,\"w\":66,\"h\":2,\"r\":0}"[..],
        &[0],          // end of the header
        &[0, 0],       // codec raw, reserved
        &[1, 0],       // count
        &[6, 0, 0, 0], // raw length
        &[1, 0],       // tile number
        &[1, 2, 3, 4], // luma rows
        &[5, 6],       // CbCr row
    ]
    .concat();
    assert_eq!(got, want);
    let u = decode(&want).unwrap();
    assert_eq!((u.capture_ms, u.send_ms), (Some(1000.0), Some(1002.0)));
    assert!(!u.refinement);
    let mut shown = vec![0; 66 * 3];
    assert!(u.apply(&mut shown));
    assert_eq!(shown, p);
}

/// A flat 64x32 tile as a bare LZ4 block (no frame header, no size prefix),
/// assembled from the LZ4 block format rather than by an encoder: Apple's
/// `COMPRESSION_LZ4_RAW` reads and writes the same.
#[test]
fn an_lz4_message_matches_the_specified_bytes() {
    let grid = Grid::new(64, 32).unwrap();
    // One literal, then a match at offset 1 for all but the last 5 of 3072
    // bytes: 3066 = 4 + 15 + 11 * 255 + 242.
    let mut block = vec![0x1f, 7, 1, 0];
    block.extend([255; 11]);
    block.push(242);
    block.extend([0x50, 7, 7, 7, 7, 7]);
    let want = [
        &b"{\"tiles\":1,\"cap\":5,\"snd\":6,\"w\":64,\"h\":32,\"r\":1}"[..],
        &[0, 1, 0, 1, 0, 0x00, 0x0c, 0, 0, 0, 0],
        &block,
    ]
    .concat();
    let u = decode(&want).unwrap();
    assert!(u.refinement);
    assert_eq!(u.bytes, vec![7; 3072]);

    let flat = vec![7; 3072];
    let ours = encode(&[0], Planes::packed(&flat, grid), grid);
    let got = payload(&ours, &[0], grid, 5, 6, true);
    let head = want.len() - block.len();
    assert_eq!(got[..head], want[..head], "everything but the block");
    assert_eq!(decode(&got).unwrap(), u);
}

#[test]
fn only_changed_tiles_travel_and_arrive_exactly() {
    // 1180x820 is not a whole number of tiles either way.
    let grid = Grid::new(1180, 820).unwrap();
    let old = picture(1180, 820);
    let mut new = old.clone();
    for (x, y) in [(5, 5), (600, 400), (1179, 819), (63, 32)] {
        new[y * 1180 + x] = 20;
        new[1180 * 820 + y / 2 * 1180 + x] = 90;
    }
    let (a, b) = (Planes::packed(&old, grid), Planes::packed(&new, grid));
    let tiles = changed_tiles(a, b, grid);
    assert_eq!(tiles, [0, 19, 237, 493]);
    assert!(changed_tiles(b, b, grid).is_empty());
    let sent = payload(&encode(&tiles, b, grid), &tiles, grid, 1, 2, false);
    let mut shown = old.clone();
    assert!(decode(&sent).unwrap().apply(&mut shown));
    assert!(shown == new);
}

#[test]
fn rows_may_be_padded() {
    let grid = Grid::new(100, 40).unwrap();
    let packed = picture(100, 40);
    let padded: Vec<u8> = packed
        .chunks(100)
        .flat_map(|r| r.iter().copied().chain([0xee; 28]))
        .collect();
    let (a, b) = (
        Planes::packed(&packed, grid),
        Planes::pitched(&padded, grid, 128),
    );
    assert!(changed_tiles(a, b, grid).is_empty());
    let all: Vec<u16> = (0..grid.count() as u16).collect();
    assert_eq!(encode(&all, a, grid), encode(&all, b, grid));
}

#[test]
fn damaged_messages_are_refused() {
    let grid = Grid::new(640, 480).unwrap();
    let p: Vec<u8> = (0..640 * 480 * 3 / 2usize)
        .map(|i| (i * i / 7 % 251) as u8)
        .collect();
    let tiles = [3, 4, 99];
    let e = encode(&tiles, Planes::packed(&p, grid), grid);
    let good = payload(&e, &tiles, grid, 1, 2, false);
    assert!(decode(&good).is_some());
    for cut in (0..good.len()).step_by(37) {
        assert!(decode(&good[..cut]).is_none(), "cut at {cut}");
    }
    let zero = good.iter().position(|&b| b == 0).unwrap();
    for at in zero..zero + 60 {
        for value in [0, 1, 0x7f, 0xff] {
            let mut bad = good.clone();
            bad[at] = value;
            let _ = decode(&bad); // must never panic, whatever comes back
        }
    }
    assert!(Grid::new(641, 480).is_none());
    assert!(Grid::new(8194, 480).is_none());
}
