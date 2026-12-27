//! Gestures from a file into whatever is on a real screen, through the real
//! sender: for trying an app the self-test knows nothing about.
//!
//! One step a line, in pixels of the screen; `#` starts a comment.
//!
//! ```text
//! say <words>            pause <ms>             park <x> <y>   (desktop pixels)
//! tap <x> <y>            drag <x> <y> <dx> <dy>                (one finger)
//! pan <x> <y> <dx> <dy>  pinch <x> <y> <from> <to>  twist <x> <y> <degrees>
//! stroke <x> <y> <x> <y> [eraser] [ramp]                        (pressure 0 to 1)
//! key <action> [tap|down|up]                                   (PROTOCOL.md 6.13)
//! ```

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::time::Duration;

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

    /// Half a second of fingers; `at` gives them for 0 to 1.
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
        for i in 1..=60 {
            std::thread::sleep(Duration::from_millis(8));
            self.remote
                .send_touches("moved", &points(f64::from(i) / 60.0))?;
        }
        std::thread::sleep(Duration::from_millis(30));
        self.remote.send_touches("ended", &[])
    }

    fn step(&self, line: &str) -> Result<()> {
        let words: Vec<&str> = line.split_whitespace().collect();
        let n: Vec<f64> = words[1..].iter().filter_map(|w| w.parse().ok()).collect();
        if !matches!(words[0], "say" | "pause" | "park" | "key") {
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
    desktop::quiet(10)?;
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
