//! Turns desktop images into what goes on the wire: GPU colour conversion,
//! then the encoder or, for a small change, the tile lane. Where the images
//! come from is `video`'s business (`od-selftest encoder` draws its own).

use std::time::Duration;

use anyhow::Result;
use opendisplay_session::tile_lane::{Limits, Packed, TileLane, Verdict};
use windows::Win32::Graphics::Direct3D11::ID3D11Texture2D;
use windows::Win32::Graphics::Dxgi::Common::DXGI_MODE_ROTATION;

use crate::annexb::Encoded;
use crate::capture::Gpu;
use crate::encoder::{Converter, Encoder, EncoderConfig};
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

pub struct Coder {
    conv: Converter,
    enc: Encoder,
    /// For a receiver that draws tiles.
    tiles: Option<(TileLane, Pictures)>,
}

impl Coder {
    /// `source`: size and rotation of the images. `tiles`: the tile budget,
    /// for a receiver that draws them.
    pub fn new(
        gpu: &Gpu,
        source: (u32, u32, DXGI_MODE_ROTATION),
        cfg: &EncoderConfig,
        tiles: Option<Limits>,
    ) -> Result<Self> {
        let (width, height, rotation) = source;
        let conv = Converter::new(gpu, width, height, cfg.width, cfg.height, cfg.fps, rotation)?;
        let enc = Encoder::new(gpu, cfg)?;
        let tiles = match tiles {
            Some(limits) => Some((
                TileLane::new(limits),
                Pictures::new(gpu, cfg.width, cfg.height)?,
            )),
            None => None,
        };
        Ok(Self { conv, enc, tiles })
    }

    /// The encoder's name and the rate it runs at.
    pub fn encoder(&self) -> (&str, u32) {
        (&self.enc.name, self.enc.fps)
    }

    /// Turn `image` into tiles or video. `video_only`: a keyframe
    /// is owed, so nothing may build on the receiver's picture. `link_busy`:
    /// earlier output is still on its way.
    pub fn step(
        &mut self,
        image: &ID3D11Texture2D,
        idr: bool,
        video_only: bool,
        link_busy: bool,
    ) -> Result<Step> {
        let nv12 = self.conv.convert(image)?;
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
