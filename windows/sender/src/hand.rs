//! The receiver's fingers (`touches`), on a thread of their own: as real
//! touch contacts, or as a mouse where the app under them needs that. They
//! move once a frame of the screen they are on, see `playback`.

use std::collections::BTreeMap;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{HWND, POINT};
use windows::Win32::Graphics::Dxgi::IDXGIOutput;
use windows::Win32::Graphics::Gdi::ClientToScreen;
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::{GetCursorPos, WindowFromPoint};

use crate::capture;
use crate::front;
use crate::input::{buttons, point};
use crate::keys;
use crate::monitor::Rect;
use crate::navigate::{Do, Navigator};
use crate::playback::{Playback, Points};
use crate::touch::{self, Fingers};

/// Between moves where the screen's frames cannot be waited for.
const FRAME: Duration = Duration::from_millis(8);
/// Blender's bar over its view, at 96 dpi.
const TOP_BAR: f64 = 26.0;

/// How the messages of a gesture of two fingers came in, for the log.
#[derive(Default)]
struct Arrivals {
    /// The first and the last.
    span: Option<(Instant, Instant)>,
    count: u32,
    /// Came right after the one before.
    paired: u32,
    timed: u32,
    filtered: u32,
}

impl Arrivals {
    fn note(&mut self, raw: &serde_json::Value, fingers: usize, now: Instant) {
        if fingers == 2 {
            let (_, last) = self.span.get_or_insert((now, now));
            if self.count > 0 && now - *last < Duration::from_millis(3) {
                self.paired += 1;
            }
            *last = now;
            self.count += 1;
            self.timed += u32::from(raw.get("t").is_some_and(|t| t.is_number()));
            self.filtered += u32::from(raw.get("filtered").is_some_and(|f| f == true));
        } else if fingers == 0 {
            let Self {
                span,
                count,
                paired,
                timed,
                filtered,
            } = std::mem::take(self);
            if let Some((first, last)) = span {
                let ms = (last - first).as_millis();
                tracing::info!(
                    "two fingers: {count} messages in {ms} ms, {paired} paired, {timed} timed, {filtered} filtered"
                );
            }
        }
    }
}

struct State {
    rect: Rect,
    arrivals: Arrivals,
    playback: Playback,
    fingers: Fingers,
    /// The fingers instead, over an app that wants a mouse.
    navigator: Navigator,
    /// Shift and Control are held down from the key strip.
    held: (bool, bool),
    stop: bool,
}

struct Shared {
    state: Mutex<State>,
    wake: Condvar,
}

pub struct Hand(Arc<Shared>);

impl Hand {
    pub fn new(rect: Rect) -> Self {
        let shared = Arc::new(Shared {
            state: Mutex::new(State {
                rect,
                arrivals: Arrivals::default(),
                playback: Playback::default(),
                fingers: Fingers::default(),
                navigator: Navigator::default(),
                held: (false, false),
                stop: false,
            }),
            wake: Condvar::new(),
        });
        let of_thread = shared.clone();
        let started = std::thread::Builder::new()
            .name("fingers".into())
            .spawn(move || run(&of_thread));
        if let Err(e) = started {
            tracing::warn!("no thread for touch: {e}");
        }
        Self(shared)
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.0.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn set_rect(&self, rect: Rect) {
        self.state().rect = rect;
    }

    pub fn touches(&self, raw: &serde_json::Value, held: (bool, bool)) {
        let mut s = self.state();
        s.held = held;
        let points = touch::points(raw);
        s.arrivals.note(raw, points.len(), Instant::now());
        if points.is_empty() && raw.get("phase").and_then(|p| p.as_str()) == Some("cancelled") {
            return s.call_off();
        }
        let t = raw.get("t").and_then(serde_json::Value::as_f64);
        s.playback.push(points, t, Instant::now());
        self.0.wake.notify_one();
    }

    /// The pen came down: the hand rests on the glass while it works.
    pub fn rest(&self) {
        let mut s = self.state();
        let todo = s.navigator.cancel();
        s.navigate(todo);
    }

    pub fn release(&self) {
        self.state().call_off();
    }
}

impl Drop for Hand {
    fn drop(&mut self) {
        let mut s = self.state();
        s.call_off();
        s.stop = true;
        drop(s);
        self.0.wake.notify_one();
    }
}

impl State {
    fn moving(&self) -> bool {
        !self.playback.is_idle() || self.fingers.held()
    }

    fn call_off(&mut self) {
        self.playback.clear();
        self.fingers.release();
        let todo = self.navigator.cancel();
        self.navigate(todo);
        self.navigator = Navigator::default();
    }

    fn frame(&mut self) {
        let now = Instant::now();
        for points in self.playback.next(now) {
            self.show(&points, now);
        }
        self.fingers.repeat();
    }

    fn show(&mut self, points: &Points, now: Instant) {
        let r = self.rect;
        let (w, h) = (f64::from(r.right - r.left), f64::from(r.bottom - r.top));
        let down: Points = points
            .iter()
            .map(|(id, (x, y))| {
                let x = f64::from(r.left) + x.clamp(0.0, 1.0) * (w - 1.0);
                let y = f64::from(r.top) + y.clamp(0.0, 1.0) * (h - 1.0);
                (*id, (x, y))
            })
            .collect();
        let pixel = |p: &(f64, f64)| POINT {
            x: p.0.round() as i32,
            y: p.1.round() as i32,
        };
        // Settled when the first one lands.
        let lands = !self.fingers.held()
            && down
                .values()
                .next()
                .map(pixel)
                .is_some_and(|p| front::profile_at(p.x, p.y).navigates);
        if lands || !self.navigator.is_idle() {
            let todo = self.navigator.update(&down, now, reach);
            return self.navigate(todo);
        }
        let down: BTreeMap<u32, POINT> = down.iter().map(|(id, p)| (*id, pixel(p))).collect();
        self.fingers.update(down, false);
    }

    fn navigate(&self, todo: Vec<Do>) {
        for step in todo {
            match step {
                Do::To((x, y)) => point(x, y),
                Do::By((x, y)) => {
                    let mut at = POINT::default();
                    if unsafe { GetCursorPos(&mut at) }.is_ok() {
                        point(at.x + x, at.y + y);
                    }
                }
                Do::Middle(true) => buttons(MOUSEEVENTF_MIDDLEDOWN, 0),
                Do::Middle(false) => buttons(MOUSEEVENTF_MIDDLEUP, 0),
                Do::Shift(on) if !self.held.0 => keys::send(VK_SHIFT.0, on),
                Do::Control(on) if !self.held.1 => keys::send(VK_CONTROL.0, on),
                Do::Shift(_) | Do::Control(_) => {}
                Do::Click => {
                    buttons(MOUSEEVENTF_LEFTDOWN, 0);
                    buttons(MOUSEEVENTF_LEFTUP, 0);
                }
            }
        }
    }
}

/// How far a pixel is below the top of the view it is in.
fn reach((x, y): (i32, i32)) -> f64 {
    let (window, mut top) = (unsafe { WindowFromPoint(POINT { x, y }) }, POINT::default());
    if window == HWND::default() || !unsafe { ClientToScreen(window, &mut top) }.as_bool() {
        return 0.0;
    }
    let dpi = f64::from(unsafe { GetDpiForWindow(window) }.max(96));
    f64::from(y - top.y) - TOP_BAR * dpi / 96.0
}

fn run(shared: &Shared) {
    let mut screen: Option<(Rect, IDXGIOutput)> = None;
    loop {
        let rect = {
            let mut s = shared.state.lock().unwrap_or_else(|e| e.into_inner());
            while !s.stop && !s.moving() {
                s = shared.wake.wait(s).unwrap_or_else(|e| e.into_inner());
            }
            if s.stop {
                return;
            }
            s.rect
        };
        if screen.as_ref().is_none_or(|(r, _)| *r != rect) {
            screen = capture::output_at(&rect).map(|o| (rect, o));
        }
        // The app has the whole frame that begins to draw what it gets.
        let asked = Instant::now();
        let waited = screen
            .as_ref()
            .is_some_and(|(_, o)| unsafe { o.WaitForVBlank() }.is_ok());
        if !waited {
            screen = None;
            std::thread::sleep(FRAME);
        } else if asked.elapsed() < Duration::from_millis(1) {
            // Just before a frame, or a screen that has none (asleep).
            std::thread::sleep(Duration::from_millis(1));
        }
        shared
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .frame();
    }
}
