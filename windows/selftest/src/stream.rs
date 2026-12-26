//! The stream without a desktop: strokes on a drawn page go through the
//! sender's coder and session over loopback TCP to a receiver that decodes
//! them. Tiles on and off take turns. Capture, injection, the app and the
//! cable are not in these figures.

use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use od_windows_sender::coder::{Coder, Step};
use od_windows_sender::encoder::{Codec, EncoderConfig, Runtime};
use od_windows_sender::pictures::Pictures;
use opendisplay_proto::control::StreamConfig;
use opendisplay_session::Now;
use opendisplay_session::sender::{SenderAction, SenderConfig, SenderEvent, SenderSession};
use opendisplay_session::tile_lane::{Limits, REFINE_DELAY};
use windows::Win32::Graphics::Dxgi::Common::DXGI_MODE_ROTATION_IDENTITY;

use crate::remote::{Remote, wall_ms};
use crate::stage::{FPS, Stage};
use crate::stats::percentile;

#[derive(clap::Args)]
pub struct Args {
    /// Stream size; the default is an iPad Air 5.
    #[arg(long, default_value_t = 2360)]
    width: u32,
    #[arg(long, default_value_t = 1640)]
    height: u32,
    #[arg(long, default_value_t = 60)]
    mbps: u32,
    /// Rounds of each kind.
    #[arg(long, default_value_t = 4)]
    rounds: u32,
    /// Seconds of drawing per round.
    #[arg(long, default_value_t = 4)]
    seconds: u32,
}

/// The sender's side of one connection.
struct Link {
    session: SenderSession,
    stream: TcpStream,
    begin: Instant,
}

impl Link {
    fn now(&self) -> Now {
        Now::new(self.begin.elapsed(), wall_ms())
    }

    fn write(&mut self, actions: Vec<SenderAction>) -> Result<()> {
        for action in actions {
            if let SenderAction::Send(frame) = action {
                self.stream.write_all(&frame)?;
            }
        }
        Ok(())
    }

    /// Answer what has arrived.
    fn serve(&mut self) -> Result<()> {
        let mut buf = [0u8; 4096];
        self.stream.set_nonblocking(true)?;
        let read = self.stream.read(&mut buf);
        self.stream.set_nonblocking(false)?;
        let now = self.now();
        if let Ok(n) = read {
            let answer = self.session.handle(now, SenderEvent::Bytes(&buf[..n]));
            self.write(answer)?;
        }
        let tick = self.session.handle(now, SenderEvent::Tick);
        self.write(tick)
    }

    fn open(remote: &Remote, size: (u32, u32)) -> Result<Self> {
        let stream = TcpStream::connect(remote.addr)?;
        stream.set_nodelay(true)?;
        let mut link = Self {
            session: SenderSession::new(SenderConfig {
                use_cursor_udp: false,
                ..Default::default()
            }),
            stream,
            begin: Instant::now(),
        };
        let now = link.now();
        let greeting = link.session.handle(now, SenderEvent::Connected);
        link.write(greeting)?;
        while !link.session.ready_for_video() {
            ensure!(link.begin.elapsed() < Duration::from_secs(5), "no hello");
            link.serve()?;
            std::thread::sleep(Duration::from_millis(1));
        }
        let config = link.session.stream_config(StreamConfig {
            codec: "hevc".into(),
            width: size.0,
            height: size.1,
            frames_per_second: FPS,
        });
        link.write(vec![config])?;
        Ok(link)
    }

    fn send(&mut self, step: Step, captured: f64) -> Result<()> {
        let now = self.now();
        let mut out = Vec::new();
        match step {
            Step::Video(units) => {
                for u in units {
                    let frame =
                        self.session
                            .push_encoded_frame(now, &u.annexb, u.idr, Some(captured));
                    out.extend(frame);
                }
            }
            Step::Tiles(t) => out = self.session.push_tiles(&t.payload(captured, now.wall_ms)),
            Step::Held | Step::Unchanged => {}
        }
        self.write(out)
    }
}

/// What one round of drawing measured.
#[derive(Default)]
struct Round {
    /// A picture ready to be sent to its ink decoded, in ms.
    ink: Vec<f64>,
    pieces: usize,
    tiles: u32,
    video: u32,
    bytes: u64,
    /// Bytes of the resting picture that differ from the source, or `None`
    /// for a stream that never gets exact.
    wrong: Option<usize>,
    sharpened: f64,
}

fn round(stage: &mut Stage, exact: &mut Pictures, tiles: bool, args: &Args) -> Result<Round> {
    let size = stage.size;
    let remote = Remote::listen(size, tiles)?;
    let mut link = Link::open(&remote, size)?;
    let config = EncoderConfig {
        codec: Codec::Hevc,
        width: size.0,
        height: size.1,
        fps: FPS,
        bitrate: args.mbps * 1_000_000,
        prefer_software: false,
    };
    let source = (size.0, size.1, DXGI_MODE_ROTATION_IDENTITY);
    let mut coder = Coder::new(&stage.gpu, source, &config, tiles.then_some(Limits::CABLE))?;
    let frame = Duration::from_secs_f64(1.0 / f64::from(FPS));
    // A second of panning first, so the stroke starts on a settled stream.
    for i in 0..FPS {
        stage.pan();
        let step = coder.step(&stage.screen, i == 0, i == 0, false)?;
        link.send(step, wall_ms())?;
        link.serve()?;
        std::thread::sleep(frame);
    }
    ensure!(
        remote.wait(2.0, |s| s.video_frames > 30)?,
        "no video arrives"
    );
    remote.shown().restart();

    let mut out = Round::default();
    let mut begun = Vec::new();
    let begin = Instant::now();
    for i in 0..args.seconds * FPS {
        let due = begin + frame * i;
        std::thread::sleep(due.saturating_duration_since(Instant::now()));
        // Four 5 px pieces a frame: 240 samples a second.
        let row = 150 + i / 100 * 60;
        let (mut x, mut end) = (150 + i % 100 * 20, 0);
        for _ in 0..4 {
            stage.ink(x, row);
            end = x + 2;
            x += 5;
        }
        let watched = remote
            .shown()
            .watch(begun.len(), end as usize, row as usize + 2);
        let started = Instant::now();
        let captured = wall_ms();
        let step = coder.step(&stage.screen, false, false, false)?;
        link.send(step, captured)?;
        if watched {
            begun.push(started);
        }
        link.serve()?;
    }
    let pieces = begun.len();
    remote.wait(1.0, |s| s.inked.len() == pieces)?;
    {
        let shown = remote.shown();
        out.ink = shown
            .inked
            .iter()
            .map(|(id, at)| at.duration_since(begun[*id]).as_secs_f64() * 1e3)
            .collect();
        (out.pieces, out.tiles) = (pieces, shown.tile_updates);
        (out.video, out.bytes) = (shown.video_frames, shown.bytes);
    }
    if tiles {
        let rested = Instant::now();
        std::thread::sleep(REFINE_DELAY);
        while coder.needs_refinement() {
            if let Some(t) = coder.refine()? {
                link.send(Step::Tiles(t), wall_ms())?;
            }
            link.serve()?;
            std::thread::sleep(coder.refine_interval());
        }
        out.sharpened = rested.elapsed().as_secs_f64();
        std::thread::sleep(Duration::from_millis(200));
        exact.load(&stage.nv12()?);
        let shown = remote.shown();
        out.wrong = Some(exact.compare(|_, want| {
            let (w, h) = shown.size;
            let luma = (0..h).map(|y| (&want.y[y * want.y_stride..][..w], y * w));
            let chroma = (0..h / 2).map(|y| (&want.c[y * want.c_stride..][..w], (h + y) * w));
            luma.chain(chroma)
                .map(|(row, at)| {
                    let got = &shown.picture[at..at + w];
                    row.iter().zip(got).filter(|(a, b)| a != b).count()
                })
                .sum()
        })?);
    }
    Ok(out)
}

fn line(name: &str, r: &Round) {
    println!(
        "{name:<10} {:>4}/{:<4} {:>5.2} {:>5.2} {:>5.2} {:>6.2} | {:>5} {:>5} | {:>7.1} KB",
        r.ink.len(),
        r.pieces,
        percentile(&r.ink, 0.5),
        percentile(&r.ink, 0.9),
        percentile(&r.ink, 0.99),
        percentile(&r.ink, 1.0),
        r.tiles,
        r.video,
        r.bytes as f64 / f64::from((r.tiles + r.video).max(1)) / 1024.0,
    );
}

pub fn run(args: &Args) -> Result<()> {
    let _runtime = Runtime::start()?;
    let mut stage = Stage::new(args.width, args.height).context("a page to draw on")?;
    let mut exact = Pictures::new(&stage.gpu, args.width, args.height)?;
    println!(
        "{}, {}x{}, HEVC {} Mbit/s, loopback TCP. Picture ready -> its ink decoded, ms",
        stage.gpu.adapter, args.width, args.height, args.mbps
    );
    println!("            arrived   p50   p90   p99    max | tiles video | per update");
    let mut all = [Round::default(), Round::default()];
    for _ in 0..args.rounds {
        for (tiles, sum) in [true, false].into_iter().zip(&mut all) {
            let r = round(&mut stage, &mut exact, tiles, args)?;
            line(if tiles { "tiles" } else { "video" }, &r);
            if let Some(wrong) = r.wrong {
                println!(
                    "           at rest: {wrong} of {} bytes differ, exact after {:.2} s",
                    args.width * args.height * 3 / 2,
                    r.sharpened
                );
            }
            sum.ink.extend(&r.ink);
            sum.pieces += r.pieces;
            sum.tiles += r.tiles;
            sum.video += r.video;
            sum.bytes += r.bytes;
        }
    }
    println!();
    line("all tiles", &all[0]);
    line("all video", &all[1]);
    Ok(())
}
