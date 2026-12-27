//! The whole way on a real desktop: the sender captures a screen with an ink
//! window on it and injects a receiver's Pencil and fingers into it.

use std::collections::HashMap;
use std::f64::consts::{FRAC_PI_2, PI};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail, ensure};
use od_windows_sender::console;
use od_windows_sender::desktop::{DesktopOptions, ScalePolicy};
use od_windows_sender::discover::{Cable, Net, Target};
use od_windows_sender::display::{self, ExistingMonitor};
use od_windows_sender::monitor::{self, Monitor, Source};
use od_windows_sender::session::{self, Options};
use opendisplay_proto::ControlMessage;
use opendisplay_proto::control::{Pencil, PencilPhase};
use windows::Win32::System::SystemInformation::GetTickCount;
use windows::Win32::UI::HiDpi::*;
use windows::Win32::UI::Input::KeyboardAndMouse::{GetLastInputInfo, LASTINPUTINFO};
use windows::Win32::UI::WindowsAndMessaging::{PEN_FLAG_ERASER, PEN_FLAG_INVERTED, SetCursorPos};

use crate::canvas::{Canvas, Log};
use crate::remote::Remote;
use crate::stats::percentile;

#[derive(clap::Args)]
pub struct Args {
    /// `primary`, or a screen by name (`DISPLAY5`), as `od-sender monitors`
    /// lists them.
    #[arg(long, default_value = "primary")]
    display: String,
    #[arg(long, default_value_t = 60)]
    mbps: u32,
    /// Rounds of drawing with tiles, and as many without.
    #[arg(long, default_value_t = 3)]
    rounds: u32,
    /// Minutes to wait for a minute without anyone at the PC.
    #[arg(long, default_value_t = 10)]
    patience: u64,
}

const IDLE: Duration = Duration::from_secs(60);
/// Pencil samples a second.
const RATE: u32 = 240;
const SAMPLES: usize = 960;
/// Every how many samples the picture is watched for the ink.
const WATCH: usize = 6;

fn idle() -> Duration {
    let mut info = LASTINPUTINFO {
        cbSize: size_of::<LASTINPUTINFO>() as u32,
        dwTime: 0,
    };
    let ticks = unsafe {
        let _ = GetLastInputInfo(&mut info);
        GetTickCount()
    };
    Duration::from_millis(ticks.wrapping_sub(info.dwTime).into())
}

/// The real sender, streaming to `remote`.
pub struct Sender {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<Result<()>>>,
}

impl Sender {
    pub fn start(remote: &Remote, source: Source, mbps: u32) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let target = Target {
            net: Net::Addr(remote.addr),
            cable: Cable::Off,
            id: None,
        };
        let options = Options {
            desktop: DesktopOptions {
                scale: ScalePolicy::Mac,
                max_fps: None,
                hevc: true,
            },
            bitrate: Some(mbps * 1_000_000),
            software_encoder: false,
            exit_on_close: true,
            status: None,
            power_saving: false,
            grace: Duration::from_secs(1),
            // The receiver says whether it takes them.
            tiles: true,
            sizing: Default::default(),
        };
        let (stopped, display) = (stop.clone(), ExistingMonitor::new(source, false));
        let thread =
            std::thread::spawn(move || session::run(target, Box::new(display), options, stopped));
        Self {
            stop,
            thread: Some(thread),
        }
    }
}

impl Drop for Sender {
    fn drop(&mut self) {
        self.stop.store(true, Relaxed);
        match self.thread.take().map(JoinHandle::join) {
            Some(Ok(Err(e))) => println!("sender: {e:#}"),
            Some(Err(_)) => println!("sender: panicked"),
            _ => {}
        }
    }
}

/// A pencil sample as an iPad sends it, normalized.
pub fn pencil(phase: PencilPhase, x: f64, y: f64, tool: Option<&str>) -> ControlMessage {
    ControlMessage::Pencil(Pencil {
        phase,
        x,
        y,
        pressure: 0.6,
        azimuth: 0.0,
        altitude: PI / 3.0,
        rotation: FRAC_PI_2,
        tool: tool.map(Into::into),
        t: None,
    })
}

/// The screen `--display` names.
pub fn screen(display: &str) -> Result<(Monitor, Source)> {
    unsafe { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)? };
    ensure!(
        !console::screen_locked(),
        "this PC is locked; the test needs its desktop"
    );
    let source = match display {
        "primary" => Source::Primary,
        name => Source::Name(format!(r"\\.\{}", name.trim_start_matches(r"\\.\"))),
    };
    Ok((monitor::pick(display::monitors(), &source)?, source))
}

/// Wait until nobody has been at the PC for `still`, for so many minutes at
/// most.
pub fn quiet(patience: u64, still: Duration) -> Result<()> {
    let patience = Instant::now() + Duration::from_secs(patience * 60);
    if idle() < still {
        println!("waiting for {still:?} without mouse or keyboard");
    }
    while idle() < still {
        if Instant::now() > patience {
            bail!("somebody is using this PC; nothing was tested");
        }
        std::thread::sleep(Duration::from_secs(1));
    }
    Ok(())
}

struct Test {
    canvas: Canvas,
    screen: Monitor,
    source: Source,
    mbps: u32,
    failures: u32,
}

/// What `draw` measured, in ms.
#[derive(Default)]
struct Drawn {
    event: Vec<f64>,
    ink: Vec<f64>,
    tiles: u32,
    video: u32,
}

impl Test {
    fn check(&mut self, ok: bool, what: &str) {
        println!("{} {what}", if ok { "ok  " } else { "FAIL" });
        self.failures += u32::from(!ok);
    }

    /// Stop rather than fight somebody for the pointer.
    fn alone(&self) -> Result<()> {
        ensure!(!self.canvas.foreign(), "somebody is using this PC; stopped");
        ensure!(!console::screen_locked(), "the PC was locked; stopped");
        Ok(())
    }

    fn connect(&self, tiles: bool) -> Result<(Remote, Sender)> {
        let remote = Remote::listen(self.screen.size(), tiles)?;
        let sender = Sender::start(&remote, self.source.clone(), self.mbps);
        ensure!(
            remote.wait(15.0, |s| s.video_frames > 0 && s.pen_lane)?,
            "no picture within 15 s"
        );
        // Input counts once the sender knows the keyframe is out, and the
        // picture sharpens meanwhile.
        std::thread::sleep(Duration::from_millis(1500));
        Ok((remote, sender))
    }

    /// Normalized, for a pixel of the screen.
    fn normal(&self, x: i32, y: i32) -> (f64, f64) {
        let (w, h) = self.screen.size();
        (
            f64::from(x) / f64::from(w - 1),
            f64::from(y) / f64::from(h - 1),
        )
    }

    fn pen(&self, phase: PencilPhase, at: (i32, i32), tool: Option<&str>) -> ControlMessage {
        let (x, y) = self.normal(at.0, at.1);
        pencil(phase, x, y, tool)
    }

    fn draw(&mut self, tiles: bool) -> Result<Drawn> {
        self.canvas.clear();
        let (remote, _sender) = self.connect(tiles)?;
        self.canvas.take();
        remote.shown().restart();
        let across = (self.screen.size().0 as usize - 300) / 6;
        let spot = |i: usize| {
            (
                150 + (i % across * 6) as i32,
                150 + (i / across * 40) as i32,
            )
        };
        let (mut sent, mut watched) = (Vec::new(), 0);
        let begin = Instant::now();
        for i in 0..SAMPLES {
            let due = begin + Duration::from_secs(1) * i as u32 / RATE;
            std::thread::sleep(due.saturating_duration_since(Instant::now()));
            let (x, y) = spot(i);
            if i % WATCH == 0 && remote.shown().watch(i, x as usize, y as usize) {
                watched += 1;
            }
            let phase = match i % across {
                0 => PencilPhase::Down,
                n if n == across - 1 || i == SAMPLES - 1 => PencilPhase::Up,
                _ => PencilPhase::Move,
            };
            sent.push(Instant::now());
            remote.send(&self.pen(phase, (x, y), None))?;
            if i % 60 == 0 {
                self.alone()?;
            }
        }
        remote.wait(1.0, |s| s.inked.len() == watched)?;
        let log = self.canvas.take();
        let left = self.screen.rect;
        let mut first: HashMap<(i32, i32), Instant> = HashMap::new();
        for p in &log.pen {
            first
                .entry((p.at.0 - left.left, p.at.1 - left.top))
                .or_insert(p.got);
        }
        let ms = |from: usize, to: Instant| to.duration_since(sent[from]).as_secs_f64() * 1e3;
        let event: Vec<f64> = (0..SAMPLES)
            .filter_map(|i| Some(ms(i, *first.get(&spot(i))?)))
            .collect();
        let shown = remote.shown();
        let ink: Vec<f64> = shown.inked.iter().map(|&(i, at)| ms(i, at)).collect();
        let (t, v) = (shown.tile_updates, shown.video_frames);
        drop(shown);
        let name = if tiles { "tiles" } else { "video" };
        self.check(
            event.len() == SAMPLES,
            &format!("{name}: {} of {SAMPLES} samples in the app", event.len()),
        );
        let missing: Vec<_> = (0..SAMPLES)
            .filter(|&i| !first.contains_key(&spot(i)))
            .map(|i| format!("{i} ({} of a stroke's {across})", i % across + 1))
            .collect();
        if !missing.is_empty() {
            println!("     missing: {}", missing.join(", "));
        }
        self.check(
            watched > 60 && ink.len() == watched,
            &format!("{name}: ink seen {} of {watched} times", ink.len()),
        );
        row(name, &event, &ink, t, v);
        if tiles {
            self.values(&log);
        }
        Ok(Drawn {
            event,
            ink,
            tiles: t,
            video: v,
        })
    }

    /// Pressure, tilt, barrel roll and the tip.
    fn values(&mut self, log: &Log) {
        let touching: Vec<_> = log.pen.iter().filter(|p| p.pressure > 0).collect();
        let all = |f: &dyn Fn(&crate::canvas::Pen) -> bool| {
            !touching.is_empty() && touching.iter().all(|p| f(p))
        };
        let seen = touching
            .first()
            .map(|p| (p.pressure, p.tilt, p.rotation))
            .unwrap_or_default();
        let values = format!(
            "pressure {} (614), tilt {:?} (30, 0), rotation {} (90)",
            seen.0, seen.1, seen.2
        );
        let ok = all(&|p| p.pressure.abs_diff(614) <= 1 && p.tilt == (30, 0) && p.rotation == 90);
        self.check(ok, &values);
        self.check(
            all(&|p| p.flags & (PEN_FLAG_ERASER | PEN_FLAG_INVERTED) == 0),
            "the tip is no eraser",
        );
    }

    /// The eraser end, and a pen that holds still for two seconds.
    fn eraser_and_hold(&mut self, remote: &Remote) -> Result<()> {
        self.canvas.take();
        let eraser = Some("eraser");
        remote.send(&self.pen(PencilPhase::Hover, (400, 400), eraser))?;
        std::thread::sleep(Duration::from_millis(30));
        remote.send(&self.pen(PencilPhase::Down, (400, 400), eraser))?;
        std::thread::sleep(Duration::from_secs(2));
        let held = self.canvas.take();
        remote.send(&self.pen(PencilPhase::Move, (420, 400), eraser))?;
        std::thread::sleep(Duration::from_millis(50));
        remote.send(&self.pen(PencilPhase::Up, (420, 400), eraser))?;
        std::thread::sleep(Duration::from_millis(200));
        let after = self.canvas.take();
        let erasing = held
            .pen
            .iter()
            .filter(|p| p.pressure > 0)
            .collect::<Vec<_>>();
        self.check(
            !erasing.is_empty() && erasing.iter().all(|p| p.flags & PEN_FLAG_ERASER != 0),
            "the other end arrives as an eraser",
        );
        self.check(
            held.cancelled + held.lifted == 0 && after.lifted == 1 && after.cancelled == 0,
            &format!(
                "a pen held still 2 s stays down (cancelled {}, lifted {} early)",
                held.cancelled, held.lifted
            ),
        );
        Ok(())
    }

    /// Two fingers pan, spread and turn at once, then rest on the glass.
    fn fingers(&mut self, remote: &Remote) -> Result<()> {
        self.canvas.take();
        let (w, h) = self.screen.size();
        let at = |t: f64| {
            // 200,100 px of pan, twice the distance, 40 degrees.
            let center = (
                f64::from(w) / 2.0 - 100.0 + 200.0 * t,
                f64::from(h) / 2.0 - 50.0 + 100.0 * t,
            );
            let (reach, turn) = (100.0 * (1.0 + t), (40.0 * t).to_radians());
            let (dx, dy) = (reach * turn.cos(), reach * turn.sin());
            let point = |id: u32, s: f64| {
                let (x, y) = (center.0 + s * dx, center.1 + s * dy);
                (id, x / f64::from(w - 1), y / f64::from(h - 1))
            };
            [point(1, -1.0), point(2, 1.0)]
        };
        remote.send_touches("began", &at(0.0))?;
        for i in 1..=60 {
            std::thread::sleep(Duration::from_millis(8));
            remote.send_touches("moved", &at(f64::from(i) / 60.0))?;
        }
        std::thread::sleep(Duration::from_millis(100));
        let moved = self.canvas.take();
        std::thread::sleep(Duration::from_secs(2));
        let held = self.canvas.take();
        remote.send_touches("ended", &[])?;
        std::thread::sleep(Duration::from_millis(200));
        let after = self.canvas.take();
        self.check(
            moved.most_fingers == 2,
            &format!("{} fingers down at once", moved.most_fingers),
        );
        let (Some(a), Some(b)) = (moved.pairs.first(), moved.pairs.last()) else {
            self.check(false, "two fingers moving");
            return Ok(());
        };
        let pan = (b.center.0 - a.center.0, b.center.1 - a.center.1);
        let (zoom, turn) = (b.distance / a.distance, (b.angle - a.angle).to_degrees());
        self.check(
            (pan.0 - 200.0).abs() < 3.0
                && (pan.1 - 100.0).abs() < 3.0
                && (zoom - 2.0).abs() < 0.03
                && (turn - 40.0).abs() < 1.0,
            &format!(
                "pan {:.0},{:.0} px (200,100), zoom {zoom:.2} (2), turn {turn:.1} (40) together",
                pan.0, pan.1
            ),
        );
        self.check(
            held.cancelled + held.lifted == 0 && after.lifted == 2 && after.cancelled == 0,
            &format!(
                "two fingers held still 2 s stay down (cancelled {}, lifted {} early)",
                held.cancelled, held.lifted
            ),
        );
        Ok(())
    }

    /// The page pans, rests 6 s and pans again: the rate must not jump.
    fn motion(&mut self, remote: &Remote) -> Result<()> {
        for (name, rest) in [("a pan", 1), ("a pan after 6 s of rest", 6)] {
            std::thread::sleep(Duration::from_secs(rest));
            self.alone()?;
            remote.shown().restart();
            self.canvas.move_page(true);
            std::thread::sleep(Duration::from_secs(3));
            self.canvas.move_page(false);
            let shown = remote.shown();
            let (frames, ages) = (shown.video_frames, shown.ages.clone());
            let mbps = shown.bytes as f64 * 8.0 / 3e6;
            drop(shown);
            self.check(
                frames > 150 && mbps < f64::from(self.mbps) * 1.25,
                &format!(
                    "{name}: {:.0} frames/s, {mbps:.0} Mbit/s, captured -> decoded p50 {:.1} p90 {:.1} p99 {:.1} ms",
                    f64::from(frames) / 3.0,
                    percentile(&ages, 0.5),
                    percentile(&ages, 0.9),
                    percentile(&ages, 0.99),
                ),
            );
        }
        Ok(())
    }
}

fn row(name: &str, event: &[f64], ink: &[f64], tiles: u32, video: u32) {
    let three = |v: &[f64]| {
        format!(
            "{:.2} / {:.2} / {:.2}",
            percentile(v, 0.5),
            percentile(v, 0.9),
            percentile(v, 0.99)
        )
    };
    println!(
        "     {name}: sample -> app {} ms, sample -> ink decoded {} ms ({tiles} tile, {video} video updates)",
        three(event),
        three(ink)
    );
}

pub fn run(args: &Args) -> Result<()> {
    let (screen, source) = screen(&args.display)?;
    quiet(args.patience, IDLE)?;
    println!(
        "{} {}x{} at {} Hz, HEVC {} Mbit/s, loopback TCP; times are p50 / p90 / p99",
        screen.device_name,
        screen.size().0,
        screen.size().1,
        display::refresh_hz(&screen.device_name).unwrap_or(0),
        args.mbps
    );
    let mut test = Test {
        canvas: Canvas::open(screen.rect).context("the ink window")?,
        screen,
        source,
        mbps: args.mbps,
        failures: 0,
    };
    let mut all = [Drawn::default(), Drawn::default()];
    for _ in 0..args.rounds {
        for (tiles, sum) in [true, false].into_iter().zip(&mut all) {
            let d = test.draw(tiles)?;
            sum.event.extend(d.event);
            sum.ink.extend(d.ink);
            sum.tiles += d.tiles;
            sum.video += d.video;
        }
    }
    let (remote, _sender) = test.connect(true)?;
    // The session's first gesture, with the pointer on another screen: it
    // must land under the fingers all the same.
    let elsewhere = display::monitors()
        .into_iter()
        .find(|m| m.device_name != test.screen.device_name);
    match elsewhere {
        Some(m) => {
            unsafe { SetCursorPos(m.rect.left + 200, m.rect.top + 200)? };
            println!("     pointer parked on {}", m.device_name);
        }
        None => println!("     one screen only: the pointer is not parked elsewhere"),
    }
    test.fingers(&remote)?;
    test.eraser_and_hold(&remote)?;
    test.motion(&remote)?;
    println!("\nall rounds");
    for (name, d) in ["tiles", "video"].iter().zip(&all) {
        row(name, &d.event, &d.ink, d.tiles, d.video);
    }
    ensure!(test.failures == 0, "{} checks failed", test.failures);
    println!("PASS");
    Ok(())
}
