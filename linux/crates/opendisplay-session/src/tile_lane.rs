//! Decides, frame by frame, whether a capture goes out as lossless tiles or
//! through the video encoder, and sharpens the picture once it rests (§6.11).
//! The counterpart of `Mac/TileLane.swift`.
//!
//! The host keeps the last picture the receiver has (the *reference*) and
//! compares every capture with that one, not with the previous capture, so a
//! skipped frame loses nothing: its changes are still in the next comparison.

use std::time::Duration;

use opendisplay_proto::tiles::{self, Grid, Planes, TILE_HEIGHT, TILE_WIDTH};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    /// Most compressed bytes one update may take: the time it holds the link.
    pub update_bytes: usize,
    /// Tiles per sharpening step, and the pause between steps.
    pub refine_tiles: usize,
    pub refine_interval: Duration,
}

impl Limits {
    /// A USB 2 cable moves 192 KB in about 5 ms.
    pub const CABLE: Self = Self {
        update_bytes: 192 << 10,
        refine_tiles: 48,
        refine_interval: Duration::from_millis(8),
    };
    pub const NETWORK: Self = Self {
        update_bytes: 64 << 10,
        refine_tiles: 12,
        refine_interval: Duration::from_millis(16),
    };
}

/// How long the picture rests before it is sharpened.
pub const REFINE_DELAY: Duration = Duration::from_millis(120);
/// Raw bytes worth trying to compress, as a multiple of the budget.
const COMPRESSION_HOPE: usize = 12;
/// After a change that turned out too big, how many captures go straight to
/// video: a pan or a playing video would pay for a comparison each frame.
/// A rest ends it, so the next stroke is not held to it.
const BACKOFF_FRAMES: u32 = 12;

#[derive(Debug, Clone, PartialEq)]
pub enum Verdict {
    /// The receiver already shows this picture.
    Unchanged,
    /// Send this, and make the capture the new reference.
    Send(Packed),
    /// Small enough for tiles, but earlier output is still under way. Offer
    /// the newest capture again once it is out.
    Held,
    /// Too much changed, or the receiver needs a video frame first.
    Video,
}

/// Tiles ready for the wire.
#[derive(Debug, Clone, PartialEq)]
pub struct Packed {
    grid: Grid,
    encoded: tiles::Encoded,
    pub tiles: Vec<u16>,
    pub refinement: bool,
}

impl Packed {
    pub fn payload(&self, capture_ms: f64, send_ms: f64) -> Vec<u8> {
        tiles::payload(
            &self.encoded,
            &self.tiles,
            self.grid,
            capture_ms.round() as i64,
            send_ms.round() as i64,
            self.refinement,
        )
    }
}

/// What went out since the last [`TileLane::take_stats`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Stats {
    pub updates: usize,
    pub tiles: usize,
    pub bytes: usize,
    pub sharpened: usize,
}

#[derive(Debug)]
pub struct TileLane {
    limits: Limits,
    /// The size of the receiver's picture; `None` while it is unknown.
    grid: Option<Grid>,
    /// Tiles the receiver shows as the codec left them.
    lossy: Vec<bool>,
    lossy_left: usize,
    cursor: usize,
    backoff: u32,
    stats: Stats,
}

impl TileLane {
    pub fn new(limits: Limits) -> Self {
        Self {
            limits,
            grid: None,
            lossy: Vec::new(),
            lossy_left: 0,
            cursor: 0,
            backoff: 0,
            stats: Stats::default(),
        }
    }

    pub fn needs_refinement(&self) -> bool {
        self.lossy_left > 0
    }

    pub fn refine_interval(&self) -> Duration {
        self.limits.refine_interval
    }

    pub fn take_stats(&mut self) -> Stats {
        std::mem::take(&mut self.stats)
    }

    /// The receiver's picture is unknown (new connection, lost frame).
    pub fn forget(&mut self) {
        self.grid = None;
        self.lossy_left = 0;
        self.backoff = 0;
    }

    /// A video frame of this size went out: that is the receiver's next
    /// picture, and the reference, lossy throughout.
    pub fn note_video(&mut self, width: usize, height: usize) {
        let Some(grid) = Grid::new(width, height) else {
            return self.forget();
        };
        self.grid = Some(grid);
        self.lossy.clear();
        self.lossy.resize(grid.count(), true);
        self.lossy_left = grid.count();
        self.cursor = 0;
    }

    /// Whether a capture must go to video whatever it shows, so the host can
    /// skip reading it back. Counts the capture.
    pub fn skips(&mut self) -> bool {
        if self.backoff > 0 {
            self.backoff -= 1;
            return true;
        }
        self.grid.is_none()
    }

    /// Compare a capture with the reference. Both are the size last given to
    /// [`TileLane::note_video`]. `link_busy`: earlier output is under way.
    pub fn offer(
        &mut self,
        reference: Planes<'_>,
        capture: Planes<'_>,
        link_busy: bool,
    ) -> Verdict {
        let Some(grid) = self.grid else {
            return Verdict::Video;
        };
        let changed = tiles::changed_tiles(reference, capture, grid);
        if changed.is_empty() {
            return Verdict::Unchanged;
        }
        let raw = changed.len() * TILE_WIDTH * TILE_HEIGHT * 3 / 2;
        if raw > self.limits.update_bytes * COMPRESSION_HOPE {
            self.backoff = BACKOFF_FRAMES;
            return Verdict::Video;
        }
        if link_busy {
            return Verdict::Held;
        }
        let encoded = tiles::encode(&changed, capture, grid);
        if encoded.body.len() > self.limits.update_bytes {
            self.backoff = BACKOFF_FRAMES;
            return Verdict::Video;
        }
        self.stats.updates += 1;
        self.stats.tiles += changed.len();
        self.stats.bytes += encoded.body.len();
        Verdict::Send(self.pack(grid, encoded, changed, false))
    }

    /// The next few tiles the codec left soft. Call only with the link idle.
    pub fn refine(&mut self, reference: Planes<'_>) -> Option<Packed> {
        self.backoff = 0;
        let grid = self.grid?;
        if self.lossy_left == 0 {
            return None;
        }
        let mut batch = Vec::with_capacity(self.limits.refine_tiles);
        while self.cursor < grid.count() && batch.len() < self.limits.refine_tiles {
            if self.lossy[self.cursor] {
                batch.push(self.cursor as u16);
            }
            self.cursor += 1;
        }
        if batch.is_empty() {
            self.lossy_left = 0;
            return None;
        }
        self.stats.sharpened += batch.len();
        let encoded = tiles::encode(&batch, reference, grid);
        Some(self.pack(grid, encoded, batch, true))
    }

    fn pack(
        &mut self,
        grid: Grid,
        encoded: tiles::Encoded,
        tiles: Vec<u16>,
        refinement: bool,
    ) -> Packed {
        for &index in &tiles {
            if std::mem::take(&mut self.lossy[usize::from(index)]) {
                self.lossy_left -= 1;
            }
        }
        Packed {
            grid,
            encoded,
            tiles,
            refinement,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const W: usize = 1180;
    const H: usize = 820;

    fn grid() -> Grid {
        Grid::new(W, H).unwrap()
    }

    fn planes(p: &[u8]) -> Planes<'_> {
        Planes::packed(p, grid())
    }

    fn picture() -> Vec<u8> {
        let luma = (0..W * H).map(|i| (40 + (i / W / 90 + i % W / 200) % 150) as u8);
        luma.chain((0..W * H / 2).map(|_| 128)).collect()
    }

    /// A square of `radius`, plain or as incompressible noise.
    fn dot(p: &mut [u8], (cx, cy): (usize, usize), radius: usize, noise: bool) {
        let mut seed = 1u32;
        for y in cy.saturating_sub(radius)..(cy + radius + 1).min(H) {
            for x in cx.saturating_sub(radius)..(cx + radius + 1).min(W) {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                p[y * W + x] = if noise { (seed >> 24) as u8 } else { 20 };
                p[W * H + y / 2 * W + x] = 90;
            }
        }
    }

    fn lane() -> TileLane {
        let mut lane = TileLane::new(Limits::CABLE);
        lane.note_video(W, H);
        lane
    }

    fn show(shown: &mut [u8], packed: &Packed) {
        let update = tiles::decode(&packed.payload(1.0, 2.0)).unwrap();
        assert!(update.apply(shown));
    }

    #[test]
    fn strokes_arrive_exactly() {
        let mut lane = lane();
        let mut now = picture();
        let mut shown = now.clone();
        for at in [(5, 5), (600, 400), (1179, 819), (63, 32), (640, 410)] {
            let before = now.clone();
            dot(&mut now, at, 6, false);
            let Verdict::Send(p) = lane.offer(planes(&before), planes(&now), false) else {
                panic!("not sent");
            };
            show(&mut shown, &p);
        }
        assert!(shown == now);
        assert_eq!(
            lane.offer(planes(&now), planes(&now), false),
            Verdict::Unchanged
        );
    }

    #[test]
    fn a_held_frame_loses_nothing() {
        let mut lane = lane();
        let base = picture();
        let mut one = base.clone();
        dot(&mut one, (100, 100), 5, false);
        assert_eq!(lane.offer(planes(&base), planes(&one), true), Verdict::Held);
        let mut two = one.clone();
        dot(&mut two, (900, 700), 5, false);
        let Verdict::Send(p) = lane.offer(planes(&base), planes(&two), false) else {
            panic!("not sent");
        };
        let mut shown = base.clone();
        show(&mut shown, &p);
        assert!(shown == two);
    }

    #[test]
    fn big_or_unknown_changes_go_to_video() {
        let base = picture();
        let mut noisy = base.clone();
        dot(&mut noisy, (590, 410), 400, true);
        let mut lane = TileLane::new(Limits::CABLE);
        assert!(lane.skips(), "no picture there yet");
        lane.note_video(W, H);
        assert!(!lane.skips());
        assert_eq!(
            lane.offer(planes(&base), planes(&noisy), false),
            Verdict::Video
        );
        // The failed attempt is not repeated for a while.
        assert_eq!((0..100).take_while(|_| lane.skips()).count(), 12);
        assert_eq!(
            lane.offer(planes(&base), planes(&noisy), false),
            Verdict::Video
        );
        lane.refine(planes(&base));
        assert!(!lane.skips(), "a rest ends the wait");
        lane.forget();
        assert!(lane.skips());
        assert!(!lane.needs_refinement());
    }

    #[test]
    fn sharpening_replaces_every_tile_once() {
        let base = picture();
        let mut shown = base.clone();
        dot(&mut shown, (500, 400), 300, false); // whatever the codec showed
        let mut lane = lane();
        let mut seen = Vec::new();
        while let Some(p) = lane.refine(planes(&base)) {
            assert!(p.refinement);
            show(&mut shown, &p);
            seen.extend(p.tiles);
        }
        assert!(!lane.needs_refinement());
        assert!(shown == base);
        assert_eq!(seen, (0..grid().count() as u16).collect::<Vec<_>>());
    }
}
