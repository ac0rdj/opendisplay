//! Gestures from a file into whatever is on a real screen, through the real
//! sender: for trying an app the self-test knows nothing about.
//!
//! One step a line, in pixels of the screen; `#` starts a comment.
//!
//! ```text
//! say <words>            pause <ms>             park <x> <y>   (desktop pixels)
//! tap <x> <y>            drag <x> <y> <dx> <dy>                (one finger)
//! pan <x> <y> <dx> <dy>  pinch <x> <y> <from> <to>  twist <x> <y> <degrees>
//! hand <x> <y> <dx> <dy> <from> <to> <degrees> ...  (all three at once; more
//!                        groups of dx dy to degrees go on without lifting)
//! stroke <x> <y> <x> <y> [eraser] [ramp]                        (pressure 0 to 1)
//! key <action> [tap|down|up]                                   (PROTOCOL.md 6.13)
//! replay <file>          (recorded `touches`, a line each: {"t": microseconds, "m": message})
//! ```

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail, ensure};
use od_windows_sender::console;
use opendisplay_proto::ControlMessage;
use opendisplay_proto::control::PencilPhase;
use windows::Win32::Foundation::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{BOOL, w};

use crate::canvas;
use crate::desktop::{self, Sender};
use crate::remote::{Remote, wall_ms};

#[derive(clap::Args)]
pub struct Args {
    file: PathBuf,
    /// The app's process. Its window comes to the front, and input stops
    /// where another app's window is in the way.
    #[arg(long)]
    pid: u32,
    #[arg(long, default_value = "primary")]
    display: String,
    #[arg(long, default_value_t = 60)]
    mbps: u32,
    /// Seconds without mouse or keyboard before it starts.
    #[arg(long, default_value_t = 60)]
    still: u64,
}

/// Somebody touched the mouse or keyboard.
static FOREIGN: AtomicBool = AtomicBool::new(false);

fn alone() -> Result<()> {
    ensure!(!FOREIGN.load(Relaxed), "somebody is using this PC; stopped");
    ensure!(!console::screen_locked(), "the PC was locked; stopped");
    Ok(())
}

extern "system" fn watch_proc(window: HWND, message: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    unsafe {
        if message == WM_INPUT && canvas::from_device(l) {
            FOREIGN.store(true, Relaxed);
        }
        DefWindowProcW(window, message, w, l)
    }
}

/// A window nobody sees, which hears of real input.
fn watch() -> Result<()> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || unsafe {
        let open = || -> Result<()> {
            let instance = GetModuleHandleW(None)?.into();
            let class = WNDCLASSW {
                lpfnWndProc: Some(watch_proc),
                hInstance: instance,
                lpszClassName: w!("OpenDisplaySelfTestWatch"),
                ..Default::default()
            };
            RegisterClassW(&class);
            let window = CreateWindowExW(
                WINDOW_EX_STYLE(0),
                class.lpszClassName,
                None,
                WINDOW_STYLE(0),
                0,
                0,
                0,
                0,
                Some(HWND_MESSAGE),
                None,
                Some(instance),
                None,
            )?;
            canvas::hear_devices(window)
        };
        let opened = open();
        let ok = opened.is_ok();
        let _ = tx.send(opened);
        let mut message = MSG::default();
        while ok && GetMessageW(&mut message, None, 0, 0).as_bool() {
            DispatchMessageW(&message);
        }
    });
    rx.recv().context("the watching thread died")?
}

fn owner(window: HWND) -> u32 {
    let mut id = 0;
    unsafe { GetWindowThreadProcessId(window, Some(&mut id)) };
    id
}

/// The app's windows are above all others until this is dropped.
struct Raised(u32);

impl Drop for Raised {
    fn drop(&mut self) {
        let _ = order(self.0, false);
    }
}

fn order(pid: u32, front: bool) -> Result<()> {
    extern "system" fn each(window: HWND, to: LPARAM) -> BOOL {
        unsafe {
            let (pid, front) = *(to.0 as *const (u32, bool));
            if owner(window) == pid
                && IsWindowVisible(window).as_bool()
                && GetWindow(window, GW_OWNER).is_err()
            {
                let place = if front { HWND_TOPMOST } else { HWND_NOTOPMOST };
                let flags = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE;
                let _ = SetWindowPos(window, Some(place), 0, 0, 0, 0, flags);
                if front {
                    let _ = SetForegroundWindow(window);
                }
            }
        }
        true.into()
    }
    let to = (pid, front);
    unsafe { EnumWindows(Some(each), LPARAM(&raw const to as isize))? };
    Ok(())
}

struct Player {
    remote: Remote,
    size: (u32, u32),
    corner: (i32, i32),
    pid: u32,
}

impl Player {
    fn normal(&self, (x, y): (f64, f64)) -> (f64, f64) {
        (
            x / f64::from(self.size.0 - 1),
            y / f64::from(self.size.1 - 1),
        )
    }

    /// The app itself is at this pixel, not a window over it.
    fn aim(&self, x: f64, y: f64) -> Result<()> {
        let at = POINT {
            x: self.corner.0 + x as i32,
            y: self.corner.1 + y as i32,
        };
        ensure!(
            owner(unsafe { WindowFromPoint(at) }) == self.pid,
            "another window is at {x},{y}; stopped"
        );
        Ok(())
    }

    /// A second and a half of fingers; `at` gives them for 0 to 1.
    fn fingers(&self, at: impl Fn(f64) -> Vec<(f64, f64)>) -> Result<()> {
        let points = |t: f64| -> Vec<_> {
            at(t)
                .into_iter()
                .zip(1..)
                .map(|(p, id)| {
                    let (x, y) = self.normal(p);
                    (id, x, y)
                })
                .collect()
        };
        self.remote.send_touches("began", &points(0.0))?;
        for i in 1..=90 {
            std::thread::sleep(Duration::from_micros(16_600));
            self.remote
                .send_touches("moved", &points(f64::from(i) / 90.0))?;
        }
        std::thread::sleep(Duration::from_millis(30));
        self.remote.send_touches("ended", &[])
    }

    /// Play a recording at its own pace, and say how evenly the picture moved
    /// while two fingers did.
    fn replay(&self, file: &str) -> Result<()> {
        let text = std::fs::read_to_string(file)?;
        let mut start = None;
        let (mut since, mut last) = (None, Instant::now());
        self.remote.shown().restart();
        let mut spans = Vec::new();
        for line in text.lines() {
            let line: serde_json::Value = serde_json::from_str(line)?;
            let at = Duration::from_micros(line["t"].as_u64().context("no t")?);
            let (begin, first) = *start.get_or_insert((Instant::now(), at));
            alone()?;
            let due = begin + (at - first);
            while Instant::now() < due {
                std::thread::sleep(Duration::from_micros(300));
            }
            self.remote.send_raw(&line["m"])?;
            let two = line["m"]["points"].as_array().is_some_and(|p| p.len() == 2);
            // A finger that rests sends nothing: not a gap in the picture.
            if let Some(from) = since.filter(|_| !two || last.elapsed().as_millis() > 25) {
                spans.push((from, last));
                since = None;
            }
            if two {
                since.get_or_insert(Instant::now());
                last = Instant::now();
            }
        }
        std::thread::sleep(Duration::from_millis(200));
        let changes = std::mem::take(&mut self.remote.shown().changes);
        let mut gaps = Vec::new();
        for (from, to) in spans.iter().filter(|(a, b)| (*b - *a).as_millis() > 200) {
            let lead = Duration::from_millis(60);
            let on: Vec<_> = changes
                .iter()
                .filter(|c| **c > *from + lead && **c < *to)
                .collect();
            gaps.extend(on.windows(2).map(|w| (*w[1] - *w[0]).as_secs_f64() * 1e3));
        }
        gaps.sort_by(f64::total_cmp);
        ensure!(!gaps.is_empty(), "nothing moved");
        let at = |q: f64| gaps[(gaps.len() as f64 * q) as usize % gaps.len()];
        let late = gaps.iter().filter(|g| **g > 25.0).count();
        println!(
            "picture: {:.1} a second, gaps 50% {:.1} 95% {:.1} 99% {:.1} ms, {:.1}% over 25 ms",
            1e3 * gaps.len() as f64 / gaps.iter().sum::<f64>(),
            at(0.5),
            at(0.95),
            at(0.99),
            100.0 * late as f64 / gaps.len() as f64
        );
        Ok(())
    }

    fn step(&self, line: &str) -> Result<()> {
        let words: Vec<&str> = line.split_whitespace().collect();
        let n: Vec<f64> = words[1..].iter().filter_map(|w| w.parse().ok()).collect();
        if !matches!(words[0], "say" | "pause" | "park" | "key" | "replay") {
            for at in n.chunks_exact(2).take(1) {
                self.aim(at[0], at[1])?;
            }
        }
        match (words[0], &n[..]) {
            ("say", _) => {}
            ("pause", &[ms]) => std::thread::sleep(Duration::from_millis(ms as u64)),
            ("park", &[x, y]) => unsafe { SetCursorPos(x as i32, y as i32)? },
            ("tap", &[x, y]) => {
                let (x, y) = self.normal((x, y));
                self.remote.send_touches("began", &[(1, x, y)])?;
                std::thread::sleep(Duration::from_millis(60));
                self.remote.send_touches("ended", &[])?;
            }
            ("drag", &[x, y, dx, dy]) => self.fingers(|t| vec![(x + dx * t, y + dy * t)])?,
            ("pan", &[x, y, dx, dy]) => self.fingers(|t| {
                let (x, y) = (x + dx * t, y + dy * t);
                vec![(x - 80.0, y), (x + 80.0, y)]
            })?,
            ("pinch", &[x, y, from, to]) => self.fingers(|t| {
                let r = (from + (to - from) * t) / 2.0;
                vec![(x - r, y), (x + r, y)]
            })?,
            ("twist", &[x, y, degrees]) => self.fingers(|t| {
                let (s, c) = (degrees * t).to_radians().sin_cos();
                vec![
                    (x - 100.0 * c, y - 100.0 * s),
                    (x + 100.0 * c, y + 100.0 * s),
                ]
            })?,
            ("hand", &[x, y, dx, dy, from, to, degrees, ref more @ ..]) => {
                let mut legs = vec![[dx, dy, to, degrees]];
                legs.extend(more.chunks_exact(4).map(|c| [c[0], c[1], c[2], c[3]]));
                self.fingers(|t| {
                    let at = t * legs.len() as f64;
                    let (mut x, mut y, mut wide, mut turn) = (x, y, from, 0.0);
                    for (i, [dx, dy, to, degrees]) in legs.iter().enumerate() {
                        let part = (at - i as f64).clamp(0.0, 1.0);
                        x += dx * part;
                        y += dy * part;
                        wide += (to - wide) * part;
                        turn += degrees * part;
                    }
                    let (s, c) = turn.to_radians().sin_cos();
                    let (a, b) = (wide / 2.0 * c, wide / 2.0 * s);
                    vec![(x - a, y - b), (x + a, y + b)]
                })?
            }
            ("stroke", &[x0, y0, x1, y1]) => {
                let tool = words.contains(&"eraser").then_some("eraser");
                let ramp = words.contains(&"ramp");
                let send = |phase, t: f64| {
                    let (x, y) = self.normal((x0 + (x1 - x0) * t, y0 + (y1 - y0) * t));
                    let mut sample = desktop::pencil(phase, x, y, tool);
                    if let (true, ControlMessage::Pencil(p)) = (ramp, &mut sample) {
                        p.pressure = t;
                    }
                    self.remote.send(&sample)
                };
                // No hover first: most iPads have none.
                send(PencilPhase::Down, 0.0)?;
                for i in 1..=120 {
                    std::thread::sleep(Duration::from_millis(4));
                    send(PencilPhase::Move, f64::from(i) / 120.0)?;
                }
                send(PencilPhase::Up, 1.0)?;
            }
            ("replay", _) if words.len() > 1 => self.replay(words[1])?,
            ("key", _) if words.len() > 1 => {
                let front = owner(unsafe { GetForegroundWindow() });
                ensure!(front == self.pid, "another app is in front; stopped");
                let phase = words.get(2).copied().unwrap_or("tap");
                self.remote.send_action(words[1], phase)?;
            }
            _ => bail!("not a step: {line}"),
        }
        Ok(())
    }
}

pub fn run(args: &Args) -> Result<()> {
    let steps = std::fs::read_to_string(&args.file)?;
    let (screen, source) = desktop::screen(&args.display)?;
    desktop::quiet(10, Duration::from_secs(args.still))?;
    watch()?;
    order(args.pid, true)?;
    let _raised = Raised(args.pid);
    let remote = Remote::listen(screen.size(), true)?;
    let _sender = Sender::start(&remote, source, args.mbps);
    ensure!(
        remote.wait(15.0, |s| s.video_frames > 0 && s.pen_lane)?,
        "no picture within 15 s"
    );
    std::thread::sleep(Duration::from_millis(1500));
    let player = Player {
        remote,
        size: screen.size(),
        corner: (screen.rect.left, screen.rect.top),
        pid: args.pid,
    };
    for line in steps.lines().map(str::trim) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        alone()?;
        println!("{:.0} {line}", wall_ms());
        player.step(line)?;
        for strip in std::mem::take(&mut player.remote.shown().strips) {
            println!("{:.0} strip {strip}", wall_ms());
        }
    }
    alone()?;
    Ok(())
}
