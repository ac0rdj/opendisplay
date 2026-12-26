//! One monitor's picture as video or lossless tiles: Desktop Duplication ->
//! GPU colour conversion -> Media Foundation encoder or tile lane. The session drives it through this
//! small surface (tests stand in for it with `fake::video`).

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use anyhow::Result;
use opendisplay_session::tile_lane::Limits;
use tracing::{info, warn};
use windows::Win32::Graphics::Dxgi::Common::DXGI_MODE_ROTATION_IDENTITY;

use crate::annexb::Encoded;
use crate::capture::{self, Capturer, Gpu, Grab};
use crate::coder::Coder;
pub use crate::coder::Step;
pub use crate::encoder::{Codec, EncoderConfig, SOFTWARE_MAX_FPS};
use crate::encoder::{Converter, Encoder};

/// Derefs to its [`Coder`] for everything that needs no new image.
pub struct Video {
    cap: Capturer,
    coder: Coder,
    /// The rate the encoder runs at (the software encoder caps it).
    pub fps: u32,
}

impl Video {
    /// Capture `device_name` (`\\.\DISPLAYn`) and encode it as `cfg` says.
    /// `tiles`: the tile budget, for a receiver that draws them.
    pub fn open(device_name: &str, cfg: &EncoderConfig, tiles: Option<Limits>) -> Result<Self> {
        let cap = Capturer::new(device_name)?;
        warn_if_discrete(&cap.gpu);
        let source = (cap.width, cap.height, cap.rotation);
        let coder = Coder::new(&cap.gpu, source, cfg, tiles)?;
        let (encoder, fps) = coder.encoder();
        info!(
            "capturing {device_name} {}x{} on {} -> {encoder} {}x{} @{fps} {:.1} Mbit/s",
            cap.width,
            cap.height,
            cap.gpu.adapter,
            cfg.width,
            cfg.height,
            cfg.bitrate as f64 / 1e6
        );
        Ok(Self { fps, cap, coder })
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

    /// The latest image as tiles or video; see [`Coder::step`].
    pub fn step(&mut self, idr: bool, video_only: bool, link_busy: bool) -> Result<Step> {
        self.coder.step(&self.cap.frame, idr, video_only, link_busy)
    }
}

impl std::ops::Deref for Video {
    type Target = Coder;
    fn deref(&self) -> &Coder {
        &self.coder
    }
}

impl std::ops::DerefMut for Video {
    fn deref_mut(&mut self) -> &mut Coder {
        &mut self.coder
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
