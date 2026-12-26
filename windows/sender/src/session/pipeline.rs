//! The capture loop of one pipeline: a small change goes out as lossless
//! tiles, a big one as video, and a picture at rest is sharpened
//! (PROTOCOL.md §5, §6.11).

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};

use anyhow::Result;
use opendisplay_session::tile_lane::{Limits, Packed, REFINE_DELAY};
use tracing::info;

use super::{Event, LOCK_POLL, wall_ms};
use crate::annexb::Encoded;
use crate::console;
use crate::video::{EncoderConfig, Step, Video};

/// Encoded frames allowed in the writer queue before capture waits. Frames
/// are never dropped after encoding (that would break P-frame references);
/// a slow link lowers the capture rate instead.
const MAX_VIDEO_IN_FLIGHT: usize = 2;
/// A keyframe asked of the encoder is asked again after this long, and the
/// encoder is rebuilt (a pipeline failure) when none came out after
/// `KEYFRAME_TIMEOUT`.
const KEYFRAME_FORCE_AGAIN: Duration = Duration::from_millis(500);
const KEYFRAME_TIMEOUT: Duration = Duration::from_secs(2);
/// How long a new capture may go without any image of the screen.
const FIRST_IMAGE_TIMEOUT: Duration = Duration::from_secs(2);
/// How often a loop that waits for the link looks again.
const LINK_POLL: Duration = Duration::from_micros(500);

/// Hands the loop's output to the session thread. Each is false once that
/// thread is gone.
struct Output<'a> {
    events: &'a Sender<Event>,
    in_flight: &'a AtomicUsize,
}

impl Output<'_> {
    fn video(&self, frames: Vec<Encoded>, cap_ms: f64) -> bool {
        frames.into_iter().all(|e| {
            self.in_flight.fetch_add(1, Ordering::Relaxed);
            let frame = Event::Encoded {
                annexb: e.annexb,
                idr: e.idr,
                cap_ms,
                black: false,
            };
            self.events.send(frame).is_ok()
        })
    }

    fn tiles(&self, tiles: &Packed, cap_ms: f64) -> bool {
        self.in_flight.fetch_add(1, Ordering::Relaxed);
        let payload = tiles.payload(cap_ms, wall_ms());
        self.events.send(Event::Tiles(payload)).is_ok()
    }

    fn waiting(&self) -> usize {
        self.in_flight.load(Ordering::Relaxed)
    }
}

pub(super) fn run(
    device_name: &str,
    cfg: &EncoderConfig,
    tiles: Option<Limits>,
    stop: &AtomicBool,
    force_idr: &AtomicBool,
    in_flight: &AtomicUsize,
    events: &Sender<Event>,
) -> Result<()> {
    let mut video = Video::open(device_name, cfg, tiles)?;
    let _ = events.send(Event::EncoderReady { fps: video.fps });
    let out = Output { events, in_flight };
    let opened = Instant::now();
    let interval = Duration::from_secs_f64(1.0 / video.fps as f64);
    let mut schedule = crate::rate::Schedule::new(interval, Instant::now());
    let mut dirty = false;
    // The link must drain before the newest image can go out.
    let mut held = false;
    let mut cap_ms = wall_ms();
    // When the picture is sharpened next, while it rests.
    let mut refine_at = Instant::now() + REFINE_DELAY;
    let (mut frames, mut window) = (0u32, Instant::now());
    let mut summary_at = Instant::now();
    let mut lock_checked = Instant::now();
    // Since when a keyframe is owed (asked for, none out yet), and when it
    // was last forced. An encoder may hold output back or ignore the
    // request, and a still desktop gives no new image to push it out.
    let mut owed: Option<Instant> = None;
    let mut forced: Option<Instant> = None;
    while !stop.load(Ordering::Relaxed) {
        if lock_checked.elapsed() >= LOCK_POLL {
            lock_checked = Instant::now();
            if console::screen_locked() {
                return Ok(()); // the caller pauses
            }
        }
        let resting = !dirty && owed.is_none();
        if held {
            std::thread::sleep(LINK_POLL);
        }
        let until = if resting && video.needs_refinement() {
            schedule.earliest().max(refine_at)
        } else {
            schedule.earliest()
        };
        let wait = until
            .saturating_duration_since(Instant::now())
            .max(Duration::from_millis(1));
        let wait = if held {
            0
        } else {
            wait.as_millis().min(50) as u32
        };
        if video.grab(wait)? {
            dirty = true;
            cap_ms = wall_ms();
        }
        if !video.have_frame() {
            if opened.elapsed() >= FIRST_IMAGE_TIMEOUT {
                anyhow::bail!("the screen gave no image within {FIRST_IMAGE_TIMEOUT:?}");
            }
            continue;
        }
        let late = video.late_output()?;
        if late.iter().any(|e| e.idr) {
            owed = None;
        }
        frames += late.len() as u32;
        if !out.video(late, cap_ms) {
            return Ok(());
        }
        if force_idr.swap(false, Ordering::Relaxed) && owed.is_none() {
            owed = Some(Instant::now());
            forced = None;
        }
        if owed.is_some_and(|t| t.elapsed() >= KEYFRAME_TIMEOUT) {
            anyhow::bail!("the encoder gave no keyframe within {KEYFRAME_TIMEOUT:?}");
        }
        let now = Instant::now();
        // While a keyframe is owed the held image is submitted again each frame.
        if !(dirty || owed.is_some()) {
            if now >= refine_at && out.waiting() == 0 {
                refine_at = now + video.refine_interval();
                if let Some(tiles) = video.refine()?
                    && !out.tiles(&tiles, wall_ms())
                {
                    return Ok(());
                }
            }
            continue;
        }
        if now < schedule.earliest() {
            continue;
        }
        let waiting = out.waiting();
        if waiting >= MAX_VIDEO_IN_FLIGHT || (held && waiting > 0) {
            held = true;
            continue; // the link is behind; the latest image goes once it drains
        }
        // Forced once, and again if the encoder seems to have ignored it.
        let idr = owed.is_some() && forced.is_none_or(|t| t.elapsed() >= KEYFRAME_FORCE_AGAIN);
        if idr {
            forced = Some(Instant::now());
        }
        let step = video.step(idr, owed.is_some(), waiting > 0)?;
        held = matches!(step, Step::Held);
        if held {
            continue;
        }
        dirty = false;
        if video.wants_keyframe() && owed.is_none() {
            owed = Some(Instant::now());
            forced = None;
        }
        let sent = match step {
            Step::Held | Step::Unchanged => true,
            Step::Tiles(tiles) => {
                schedule.took(now);
                frames += 1;
                refine_at = now + REFINE_DELAY;
                out.tiles(&tiles, cap_ms)
            }
            Step::Video(units) => {
                schedule.took(now);
                if units.iter().any(|e| e.idr) {
                    owed = None;
                }
                frames += units.len() as u32;
                refine_at = now + REFINE_DELAY;
                out.video(units, cap_ms)
            }
        };
        if !sent {
            return Ok(());
        }
        if window.elapsed() >= Duration::from_secs(2) {
            let _ = events.send(Event::PipelineFps(
                frames as f64 / window.elapsed().as_secs_f64(),
            ));
            frames = 0;
            window = Instant::now();
        }
        if summary_at.elapsed() >= Duration::from_secs(10) {
            summary_at = Instant::now();
            if let Some(line) = video.tile_summary() {
                info!("{line}");
            }
        }
    }
    Ok(())
}
