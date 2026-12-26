//! Encoders and tiles without a desktop: a drawn page pans over a texture the
//! size of the stream, through the sender's own converter, encoder and tile
//! lane, and the receiver's decoder says what is left of the picture.

use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use od_windows_receiver::mf;
use od_windows_sender::encoder::{Codec, Encoder, EncoderConfig, Runtime};
use od_windows_sender::pictures::Pictures;
use opendisplay_proto::tiles::{Grid, Planes};
use opendisplay_session::tile_lane::{Limits, TileLane, Verdict};

use crate::stage::{FPS, Stage};
use crate::stats::percentile;

#[derive(clap::Args)]
pub struct Args {
    /// Stream size; the default is an iPad Air 5.
    #[arg(long, default_value_t = 2360)]
    width: u32,
    #[arg(long, default_value_t = 1640)]
    height: u32,
    /// Bitrates to try, in Mbit/s.
    #[arg(long, value_delimiter = ',', default_value = "20,40,72")]
    mbps: Vec<u32>,
    /// Frames per pan, at 60 a second.
    #[arg(long, default_value_t = 90)]
    frames: u32,
    /// Seconds of rest before the last pan.
    #[arg(long, default_value_t = 6)]
    rest: u64,
}

/// Luma PSNR in dB.
fn psnr(want: Planes<'_>, got: &[u8], grid: Grid) -> f64 {
    let mut sum = 0u64;
    for y in 0..grid.height {
        let a = &want.y[y * want.y_stride..][..grid.width];
        let b = &got[y * grid.width..][..grid.width];
        let row: u32 = a
            .iter()
            .zip(b)
            .map(|(a, b)| u32::from(a.abs_diff(*b)).pow(2))
            .sum();
        sum += u64::from(row);
    }
    let mse = sum as f64 / (grid.width * grid.height) as f64;
    10.0 * (255.0f64 * 255.0 / mse.max(1e-9)).log10()
}

#[derive(Default)]
struct Pan {
    encode_ms: Vec<f64>,
    bytes: Vec<usize>,
    decode_ms: Vec<f64>,
    psnr: Vec<f64>,
    late: u32,
}

struct Bench {
    stage: Stage,
    pictures: Pictures,
    decoding: mf::Gpu,
    grid: Grid,
}

impl Bench {
    /// Pan `frames` frames at 60 a second through `encoder`. The picture is
    /// scored every 8th frame, off the encoder's clock.
    fn pan(
        &mut self,
        encoder: &mut Encoder,
        decoder: &mut mf::Decoder,
        frames: u32,
        first: bool,
    ) -> Result<Pan> {
        let mut out = Pan::default();
        let begin = Instant::now();
        for i in 0..frames {
            let due = begin + Duration::from_secs_f64(f64::from(i) / f64::from(FPS));
            std::thread::sleep(due.saturating_duration_since(Instant::now()));
            self.stage.pan();
            let started = Instant::now();
            let nv12 = self.stage.nv12()?;
            let units = encoder.encode(&nv12, first && i == 0)?;
            out.encode_ms.push(started.elapsed().as_secs_f64() * 1e3);
            out.bytes.push(units.iter().map(|u| u.annexb.len()).sum());
            let started = Instant::now();
            let mut shown = None;
            for unit in &units {
                shown = decoder.decode(&unit.annexb)?;
            }
            let Some(shown) = shown else {
                out.late += 1;
                continue;
            };
            self.decoding.finish()?;
            out.decode_ms.push(started.elapsed().as_secs_f64() * 1e3);
            if i % 8 == 7 || (!first && i < 8) {
                self.pictures.load(&nv12);
                let got = shown.read_nv12(&self.decoding)?;
                let grid = self.grid;
                out.psnr
                    .push(self.pictures.compare(|_, want| psnr(want, &got, grid))?);
            }
        }
        Ok(out)
    }

    fn encoder(&self, codec: Codec, mbps: u32) -> Result<Encoder> {
        Encoder::new(
            &self.stage.gpu,
            &EncoderConfig {
                codec,
                width: self.stage.size.0,
                height: self.stage.size.1,
                fps: FPS,
                bitrate: mbps * 1_000_000,
                prefer_software: false,
            },
        )
    }

    fn decoder(&self, codec: Codec) -> Result<mf::Decoder> {
        Ok(match codec {
            Codec::H264 => mf::Decoder::new(&self.decoding, false)?,
            Codec::Hevc => mf::Decoder::hevc(&self.decoding, self.stage.size)?,
        })
    }
}

fn mbps(bytes: &[usize]) -> f64 {
    bytes.iter().sum::<usize>() as f64 * 8.0 * f64::from(FPS) / bytes.len() as f64 / 1e6
}

fn row(name: &str, pan: &Pan) {
    // The first ten frames hold the keyframe and the rate control's start.
    let settled = |v: &[f64]| v[v.len().min(10)..].to_vec();
    let encode = settled(&pan.encode_ms);
    let least = pan.psnr.iter().copied().fold(f64::NAN, f64::min);
    println!(
        "{name:<26} {:>5.1} {:>5.1} {:>5.1} | {:>5.1} | {:>5.1} {:>4} KB | {:>5.1} {:>5.1} | {}",
        percentile(&encode, 0.5),
        percentile(&encode, 0.9),
        percentile(&encode, 0.99),
        percentile(&settled(&pan.decode_ms), 0.5),
        mbps(&pan.bytes[pan.bytes.len().min(10)..]),
        pan.bytes.iter().max().unwrap_or(&0) >> 10,
        percentile(&pan.psnr, 0.5),
        least,
        pan.late,
    );
}

pub fn run(args: &Args) -> Result<()> {
    let _runtime = Runtime::start()?;
    let receiving = mf::Runtime::start()?;
    let stage = Stage::new(args.width, args.height)?;
    println!(
        "{}, {}x{} at {FPS} fps, panning 11x5 px a frame",
        stage.gpu.adapter, args.width, args.height
    );
    let mut bench = Bench {
        pictures: Pictures::new(&stage.gpu, args.width, args.height)?,
        decoding: mf::Gpu::new(&receiving, None)?,
        grid: Grid::new(args.width as usize, args.height as usize).context("odd size")?,
        stage,
    };
    println!(
        "{:<26} convert+encode p50/90/99 | dec50 | Mbit/s, most | PSNR 50/min | late",
        ""
    );
    for codec in [Codec::H264, Codec::Hevc] {
        for &rate in &args.mbps {
            let mut encoder = bench.encoder(codec, rate)?;
            let mut decoder = bench.decoder(codec)?;
            let pan = bench.pan(&mut encoder, &mut decoder, args.frames, true)?;
            row(&format!("{codec:?} {rate} Mbit/s"), &pan);
        }
    }
    println!("\nafter {} s without a frame:", args.rest);
    let highest = args.mbps.last().copied().unwrap_or(72);
    let rates = args.mbps.iter().map(|&rate| (Codec::Hevc, rate));
    for (codec, rate) in [(Codec::H264, highest)].into_iter().chain(rates) {
        let mut encoder = bench.encoder(codec, rate)?;
        let mut decoder = bench.decoder(codec)?;
        bench.pan(&mut encoder, &mut decoder, args.frames, true)?;
        std::thread::sleep(Duration::from_secs(args.rest));
        let pan = bench.pan(&mut encoder, &mut decoder, args.frames, false)?;
        println!(
            "{codec:?} {rate} Mbit/s: first 10 frames {:.0} Mbit/s, first 30 {:.0}, largest {} KB, \
             PSNR of the first frames {:.1?}",
            mbps(&pan.bytes[..10]),
            mbps(&pan.bytes[..30]),
            pan.bytes.iter().max().unwrap_or(&0) >> 10,
            &pan.psnr[..pan.psnr.len().min(4)],
        );
    }
    tiles(&mut bench)
}

/// What a stroke costs as tiles, from the captured picture to the bytes.
fn tiles(bench: &mut Bench) -> Result<()> {
    let mut lane = TileLane::new(Limits::CABLE);
    let nv12 = bench.stage.nv12()?;
    bench.pictures.load(&nv12);
    bench.pictures.accept();
    lane.note_video(bench.grid.width, bench.grid.height);
    let (mut total, mut compare, mut bytes) = (Vec::new(), Vec::new(), Vec::new());
    for i in 0..240 {
        std::thread::sleep(Duration::from_millis(8));
        for piece in 0..4 {
            bench
                .stage
                .ink(200 + (i * 4 + piece) % 380 * 5, 300 + i / 95 * 40);
        }
        let started = Instant::now();
        let nv12 = bench.stage.nv12()?;
        bench.pictures.load(&nv12);
        let (verdict, took) = bench.pictures.compare(|old, new| {
            let at = Instant::now();
            (lane.offer(old, new, false), at.elapsed())
        })?;
        if let Verdict::Send(packed) = verdict {
            bench.pictures.accept();
            bytes.push(packed.payload(1.0, 2.0).len() as f64);
            total.push(started.elapsed().as_secs_f64() * 1e3);
            compare.push(took.as_secs_f64() * 1e3);
        }
    }
    println!(
        "\ntiles, a 20 px piece of a stroke: {} of 240 sent, {:.0} bytes (p99 {:.0})\n  \
         convert+read back+compare+pack p50 {:.2} p90 {:.2} p99 {:.2} ms, compare+pack p50 {:.2} ms",
        total.len(),
        percentile(&bytes, 0.5),
        percentile(&bytes, 0.99),
        percentile(&total, 0.5),
        percentile(&total, 0.9),
        percentile(&total, 0.99),
        percentile(&compare, 0.5),
    );
    Ok(())
}
