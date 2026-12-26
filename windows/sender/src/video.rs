//! One monitor's picture as video or lossless tiles: Desktop Duplication ->
//! GPU colour conversion -> Media Foundation encoder or tile lane. The session drives it through this
//! small surface (tests stand in for it with `fake::video`).

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use anyhow::Result;
use opendisplay_session::tile_lane::{Limits, Packed, TileLane, Verdict};
use tracing::{info, warn};
use windows::Win32::Graphics::Dxgi::Common::DXGI_MODE_ROTATION_IDENTITY;

use crate::annexb::Encoded;
use crate::capture::{self, Capturer, Gpu, Grab};
pub use crate::encoder::{Codec, EncoderConfig, SOFTWARE_MAX_FPS};
use crate::encoder::{Converter, Encoder};
use crate::pictures::Pictures;

/// What the newest image turned into.
pub enum Step {
    /// The access units the encoder gave back.
    Video(Vec<Encoded>),
    Tiles(Packed),
    /// It waits for the link; step again once that is idle.
    Held,
    /// The receiver already shows it.
    Unchanged,
}

pub struct Video {
    /// For a receiver that draws tiles.
    tiles: Option<(TileLane, Pictures)>,
    cap: Capturer,
    conv: Converter,
    enc: Encoder,
    /// The rate the encoder runs at (the software encoder caps it).
    pub fps: u32,
}

impl Video {
    /// Capture `device_name` (`\\.\DISPLAYn`) and encode it as `cfg` says.
    /// `tiles`: the tile budget, for a receiver that draws them.
    pub fn open(device_name: &str, cfg: &EncoderConfig, tiles: Option<Limits>) -> Result<Self> {
        let cap = Capturer::new(device_name)?;
        let conv = Converter::new(
            &cap.gpu,
            cap.width,
            cap.height,
            cfg.width,
            cfg.height,
            cfg.fps,
            cap.rotation,
        )?;
        warn_if_discrete(&cap.gpu);
        let enc = Encoder::new(&cap.gpu, cfg)?;
        let tiles = match tiles {
            Some(limits) => Some((
                TileLane::new(limits),
                Pictures::new(&cap.gpu, cfg.width, cfg.height)?,
            )),
            None => None,
        };
        info!(
            "capturing {device_name} {}x{} on {} -> {} {}x{} @{} {:.1} Mbit/s",
            cap.width,
            cap.height,
            cap.gpu.adapter,
            enc.name,
            cfg.width,
            cfg.height,
            enc.fps,
            cfg.bitrate as f64 / 1e6
        );
        Ok(Self {
            tiles,
            fps: enc.fps,
            cap,
            conv,
            enc,
        })
    }

    /// Wait up to `timeout_ms` for a new desktop image; whether one came.
    /// An error means the duplication is gone: open a new `Video`.
    pub fn grab(&mut self, timeout_ms: u32) -> Result<bool> {
        Ok(matches!(self.cap.grab(timeout_ms)?, Grab::New))
    }

    /// Whether there is an image to encode yet.
    pub fn have_frame(&self) -> bool {
        self.cap.have_frame
    }

    /// Turn the latest image into tiles or video. `video_only`: a keyframe
    /// is owed, so nothing may build on the receiver's picture. `link_busy`:
    /// earlier output is still on its way.
    pub fn step(&mut self, idr: bool, video_only: bool, link_busy: bool) -> Result<Step> {
        let nv12 = self.conv.convert(&self.cap.frame)?;
        if let Some((lane, pictures)) = &mut self.tiles {
            pictures.load(&nv12);
            if video_only {
                lane.forget();
            }
            if !lane.skips() && !self.enc.is_pending() {
                match pictures.compare(|old, new| lane.offer(old, new, link_busy))? {
                    Verdict::Send(tiles) => {
                        pictures.accept();
                        return Ok(Step::Tiles(tiles));
                    }
                    Verdict::Held => return Ok(Step::Held),
                    Verdict::Unchanged => return Ok(Step::Unchanged),
                    Verdict::Video => {}
                }
            }
        }
        let units = self.enc.encode(&nv12, idr)?;
        if let Some((lane, pictures)) = &mut self.tiles {
            let (width, height) = pictures.size();
            pictures.accept();
            lane.note_video(width, height);
        }
        Ok(Step::Video(units))
    }

    /// Access units an encoder that held them back has finished since.
    pub fn late_output(&mut self) -> Result<Vec<Encoded>> {
        if self.enc.is_pending() {
            self.enc.drain()
        } else {
            Ok(Vec::new())
        }
    }

    /// Whether parts of the receiver's picture are as the codec left them.
    pub fn needs_refinement(&self) -> bool {
        !self.enc.is_pending() && matches!(&self.tiles, Some((lane, _)) if lane.needs_refinement())
    }

    pub fn refine_interval(&self) -> Duration {
        self.tiles
            .as_ref()
            .map_or(Duration::ZERO, |(lane, _)| lane.refine_interval())
    }

    /// The next few of those parts, exact. Only while the picture rests.
    pub fn refine(&mut self) -> Result<Option<Packed>> {
        if !self.needs_refinement() {
            return Ok(None);
        }
        let Some((lane, pictures)) = &mut self.tiles else {
            return Ok(None);
        };
        pictures.reference(|picture| lane.refine(picture))
    }

    /// One line about the tiles sent since the last call, if any were.
    pub fn tile_summary(&mut self) -> Option<String> {
        let stats = self.tiles.as_mut()?.0.take_stats();
        (stats != Default::default()).then(|| {
            format!(
                "tiles: {} updates, {} tiles, {} KB, sharpened {}",
                stats.updates,
                stats.tiles,
                stats.bytes >> 10,
                stats.sharpened
            )
        })
    }

    /// Whether the encoder dropped an output it could not make conform
    /// (§5.1) since the last call: the receiver needs a keyframe.
    pub fn wants_keyframe(&mut self) -> bool {
        self.enc.take_wants_keyframe()
    }
}

/// Encode a black picture at the stream size on the GPU that scans out
/// `device_name`, without Desktop Duplication (which the lock screen
/// denies). Returns the encoder's rate and what it produced for up to a few
/// submissions, stopping at the first keyframe.
pub fn black_keyframe(device_name: &str, cfg: &EncoderConfig) -> Result<(u32, Vec<Encoded>)> {
    let gpu = capture::output_gpu(device_name)?;
    let black = capture::black_frame(&gpu, cfg.width, cfg.height)?;
    let mut conv = Converter::new(
        &gpu,
        cfg.width,
        cfg.height,
        cfg.width,
        cfg.height,
        cfg.fps,
        DXGI_MODE_ROTATION_IDENTITY,
    )?;
    let mut enc = Encoder::new(&gpu, cfg)?;
    let mut out = Vec::new();
    // An asynchronous hardware encoder can hold the first frames back.
    for i in 0..8 {
        let nv12 = conv.convert(&black)?;
        out.extend(enc.encode(&nv12, i == 0)?);
        if out.iter().any(|e| e.idr) {
            break;
        }
        std::thread::sleep(Duration::from_secs_f64(1.0 / enc.fps as f64));
    }
    Ok((enc.fps, out))
}

/// A virtual monitor rendered on the discrete GPU keeps it awake (and the
/// driver picks the GPU with the most memory unless told otherwise).
fn warn_if_discrete(gpu: &Gpu) {
    static WARNED: AtomicBool = AtomicBool::new(false);
    if let Some((name, luid)) = capture::power_saving_adapter()
        && !capture::same_luid(luid, gpu.luid)
        && !WARNED.swap(true, Ordering::Relaxed)
    {
        warn!(
            "the screen being streamed renders on {}, not on the power-saving {name}; \
             run `od-sender install-driver` again to move the virtual monitor to {name}",
            gpu.adapter
        );
    }
}

/// Whether a GPU here encodes HEVC.
pub fn has_hevc() -> bool {
    // On a thread of its own: COM must be set up, whatever the caller did.
    std::thread::spawn(|| Runtime::start().is_ok_and(|_runtime| crate::encoder::has_hevc()))
        .join()
        .unwrap_or(false)
}

/// COM and Media Foundation for a thread (see `encoder::Runtime`).
pub use crate::encoder::Runtime;
