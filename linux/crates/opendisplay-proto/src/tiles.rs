//! Lossless tiles (§6.11): the parts of the picture that changed, as raw NV12
//! with LZ4, instead of a pass through the video codec.
//!
//! The counterpart of `Shared/TileStream.swift`; the byte layout must match it.

use serde::Deserialize;

/// `hello.features` entry of a receiver that draws tiles over the video.
pub const FEATURE: &str = "tiles1";
pub const TILE_WIDTH: usize = 64;
pub const TILE_HEIGHT: usize = 32;
pub const MAX_DIMENSION: usize = 8192;
const MARKER: &[u8] = b"{\"tiles\":1,";
const RAW: u8 = 0;
const LZ4: u8 = 1;

/// The tiles of a 4:2:0 picture, row by row. Edge tiles are cut to it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Grid {
    pub width: usize,
    pub height: usize,
}

/// Luma pixels of one tile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TileRect {
    pub x: usize,
    pub y: usize,
    pub w: usize,
    pub h: usize,
}

impl Grid {
    /// `None` unless both sizes are even and within [`MAX_DIMENSION`].
    pub fn new(width: usize, height: usize) -> Option<Self> {
        let ok = |v: usize| (2..=MAX_DIMENSION).contains(&v) && v % 2 == 0;
        (ok(width) && ok(height)).then_some(Self { width, height })
    }

    pub fn cols(&self) -> usize {
        self.width.div_ceil(TILE_WIDTH)
    }

    pub fn rows(&self) -> usize {
        self.height.div_ceil(TILE_HEIGHT)
    }

    pub fn count(&self) -> usize {
        self.cols() * self.rows()
    }

    pub fn rect(&self, index: usize) -> TileRect {
        let x = index % self.cols() * TILE_WIDTH;
        let y = index / self.cols() * TILE_HEIGHT;
        TileRect {
            x,
            y,
            w: TILE_WIDTH.min(self.width - x),
            h: TILE_HEIGHT.min(self.height - y),
        }
    }

    /// Luma plus half as much chroma.
    pub fn byte_count(&self, index: usize) -> usize {
        let r = self.rect(index);
        r.w * r.h * 3 / 2
    }
}

/// Borrowed NV12 planes: each a run of rows, `stride` bytes apart.
#[derive(Clone, Copy)]
pub struct Planes<'a> {
    pub y: &'a [u8],
    pub y_stride: usize,
    pub c: &'a [u8],
    pub c_stride: usize,
}

impl<'a> Planes<'a> {
    /// A picture whose chroma rows follow its luma rows directly.
    pub fn packed(nv12: &'a [u8], grid: Grid) -> Self {
        Self::pitched(nv12, grid, grid.width)
    }

    /// As [`Planes::packed`], with rows `pitch` bytes apart (a mapped texture).
    pub fn pitched(nv12: &'a [u8], grid: Grid, pitch: usize) -> Self {
        let (y, c) = nv12.split_at(pitch * grid.height);
        Self {
            y,
            y_stride: pitch,
            c,
            c_stride: pitch,
        }
    }

    fn luma(&self, row: usize, x: usize, w: usize) -> &'a [u8] {
        &self.y[row * self.y_stride + x..][..w]
    }

    fn chroma(&self, row: usize, x: usize, w: usize) -> &'a [u8] {
        &self.c[row * self.c_stride + x..][..w]
    }
}

/// Indexes of the tiles that differ, ascending. Whole rows are compared first,
/// so an unchanged picture costs one comparison per row.
pub fn changed_tiles(a: Planes<'_>, b: Planes<'_>, grid: Grid) -> Vec<u16> {
    let mut changed = Vec::new();
    let mut hit = vec![false; grid.cols()];
    let mark = |hit: &mut [bool], a: &[u8], b: &[u8]| {
        if a != b {
            for ((hit, a), b) in hit
                .iter_mut()
                .zip(a.chunks(TILE_WIDTH))
                .zip(b.chunks(TILE_WIDTH))
            {
                *hit = *hit || a != b;
            }
        }
    };
    for row in 0..grid.rows() {
        let top = row * TILE_HEIGHT;
        let bottom = (top + TILE_HEIGHT).min(grid.height);
        hit.fill(false);
        for y in top..bottom {
            mark(&mut hit, a.luma(y, 0, grid.width), b.luma(y, 0, grid.width));
        }
        // A chroma row is as many bytes wide as a luma row.
        for y in top / 2..bottom / 2 {
            mark(
                &mut hit,
                a.chroma(y, 0, grid.width),
                b.chroma(y, 0, grid.width),
            );
        }
        let first = row * grid.cols();
        changed.extend(
            hit.iter()
                .enumerate()
                .filter(|(_, h)| **h)
                .map(|(col, _)| (first + col) as u16),
        );
    }
    changed
}

/// Tiles copied out of a picture, compressed when that helps.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Encoded {
    codec: u8,
    raw_length: usize,
    pub body: Vec<u8>,
}

pub fn encode(tiles: &[u16], picture: Planes<'_>, grid: Grid) -> Encoded {
    let raw_length = tiles.iter().map(|&t| grid.byte_count(t.into())).sum();
    let mut raw = Vec::with_capacity(raw_length);
    for &index in tiles {
        let r = grid.rect(index.into());
        for y in r.y..r.y + r.h {
            raw.extend_from_slice(picture.luma(y, r.x, r.w));
        }
        for y in r.y / 2..(r.y + r.h) / 2 {
            raw.extend_from_slice(picture.chroma(y, r.x, r.w));
        }
    }
    let packed = lz4_flex::block::compress(&raw);
    if packed.len() < raw_length {
        Encoded {
            codec: LZ4,
            raw_length,
            body: packed,
        }
    } else {
        Encoded {
            codec: RAW,
            raw_length,
            body: raw,
        }
    }
}

/// The wire payload. `refinement`: the tiles only sharpen what the codec left soft.
pub fn payload(
    encoded: &Encoded,
    tiles: &[u16],
    grid: Grid,
    capture_ms: i64,
    send_ms: i64,
    refinement: bool,
) -> Vec<u8> {
    let head = format!(
        "{{\"tiles\":1,\"cap\":{capture_ms},\"snd\":{send_ms},\"w\":{},\"h\":{},\"r\":{}}}",
        grid.width, grid.height, refinement as u8
    );
    let mut out = Vec::with_capacity(head.len() + 9 + tiles.len() * 2 + encoded.body.len());
    out.extend_from_slice(head.as_bytes());
    out.extend_from_slice(&[0, encoded.codec, 0]);
    out.extend_from_slice(&(tiles.len() as u16).to_le_bytes());
    out.extend_from_slice(&(encoded.raw_length as u32).to_le_bytes());
    for index in tiles {
        out.extend_from_slice(&index.to_le_bytes());
    }
    out.extend_from_slice(&encoded.body);
    out
}

/// One received message, decompressed and checked against its own grid.
#[derive(Debug, Clone, PartialEq)]
pub struct Update {
    pub grid: Grid,
    pub capture_ms: Option<f64>,
    pub send_ms: Option<f64>,
    pub refinement: bool,
    pub tiles: Vec<u16>,
    /// Every tile's bytes, in `tiles` order.
    pub bytes: Vec<u8>,
}

#[derive(Deserialize)]
struct Head {
    w: usize,
    h: usize,
    cap: Option<f64>,
    snd: Option<f64>,
    r: Option<u8>,
}

pub fn is_tile_message(payload: &[u8]) -> bool {
    payload.starts_with(MARKER)
}

/// `None` for anything malformed: every length is checked before it is used.
pub fn decode(payload: &[u8]) -> Option<Update> {
    if !is_tile_message(payload) {
        return None;
    }
    let end = payload.iter().take(512).position(|&b| b == 0)?;
    let head: Head = serde_json::from_slice(&payload[..end]).ok()?;
    let grid = Grid::new(head.w, head.h)?;
    let (fixed, rest) = payload[end + 1..].split_at_checked(8)?;
    let codec = fixed[0];
    let count = usize::from(u16::from_le_bytes([fixed[2], fixed[3]]));
    let raw_length = u32::from_le_bytes([fixed[4], fixed[5], fixed[6], fixed[7]]) as usize;
    if count == 0 || count > grid.count() {
        return None;
    }
    let (list, body) = rest.split_at_checked(count * 2)?;
    let tiles: Vec<u16> = list
        .chunks_exact(2)
        .map(|b| u16::from_le_bytes([b[0], b[1]]))
        .collect();
    if tiles.iter().any(|&t| usize::from(t) >= grid.count()) {
        return None;
    }
    let total: usize = tiles.iter().map(|&t| grid.byte_count(t.into())).sum();
    if total != raw_length {
        return None;
    }
    let bytes = match codec {
        RAW => body.to_vec(),
        LZ4 => lz4_flex::block::decompress(body, raw_length).ok()?,
        _ => return None,
    };
    (bytes.len() == raw_length).then_some(Update {
        grid,
        capture_ms: head.cap,
        send_ms: head.snd,
        refinement: head.r == Some(1),
        tiles,
        bytes,
    })
}

impl Update {
    /// Draw the tiles over a packed NV12 `picture` of the same size; false,
    /// changing nothing, when it has another size.
    pub fn apply(&self, picture: &mut [u8]) -> bool {
        let Grid { width, height } = self.grid;
        if picture.len() != width * height * 3 / 2 {
            return false;
        }
        let (luma, chroma) = picture.split_at_mut(width * height);
        let mut from = &self.bytes[..];
        let mut row = |to: &mut [u8]| {
            let (now, rest) = from.split_at(to.len());
            to.copy_from_slice(now);
            from = rest;
        };
        for &index in &self.tiles {
            let r = self.grid.rect(index.into());
            for y in r.y..r.y + r.h {
                row(&mut luma[y * width + r.x..][..r.w]);
            }
            for y in r.y / 2..(r.y + r.h) / 2 {
                row(&mut chroma[y * width + r.x..][..r.w]);
            }
        }
        true
    }
}

#[cfg(test)]
#[path = "tiles_tests.rs"]
mod tests;
