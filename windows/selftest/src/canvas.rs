//! A full-screen window that inks the pen straight from WM_POINTER, as a
//! simple drawing app does, and writes down everything that reaches it.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering::Relaxed};
use std::sync::{Mutex, MutexGuard, mpsc};
use std::thread::JoinHandle;
use std::time::Instant;

use anyhow::{Context, Result};
use od_windows_sender::monitor::Rect;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Dwm::DwmFlush;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::Pointer::*;
use windows::Win32::UI::Input::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::w;

use crate::artwork::Image;

#[derive(Clone, Copy)]
pub struct Pen {
    /// Screen pixels.
    pub at: (i32, i32),
    pub got: Instant,
    pub pressure: u32,
    pub tilt: (i32, i32),
    pub rotation: u32,
    /// PEN_FLAG_*
    pub flags: u32,
}

/// Two fingers at one moment.
#[derive(Clone, Copy)]
pub struct Pair {
    pub center: (f64, f64),
    pub distance: f64,
    /// Radians.
    pub angle: f64,
}

#[derive(Default)]
pub struct Log {
    pub pen: Vec<Pen>,
    fingers: BTreeMap<u32, (i32, i32)>,
    pub pairs: Vec<Pair>,
    pub most_fingers: usize,
    /// Fingers and pens Windows lifted, and those that lifted by themselves.
    pub cancelled: u32,
    pub lifted: u32,
    /// Input from a real mouse or keyboard.
    pub foreign: u32,
}

static LOG: Mutex<Option<Log>> = Mutex::new(None);
/// The part of the page on screen follows this many frames of panning.
static MOVING: AtomicBool = AtomicBool::new(false);
static SHIFT: AtomicU32 = AtomicU32::new(0);
static PAGE: Mutex<Option<(Image, Rect)>> = Mutex::new(None);
const MARGIN: u32 = 400;

pub struct Canvas {
    window: isize,
    thread: Option<JoinHandle<()>>,
}

impl Canvas {
    pub fn open(rect: Rect) -> Result<Self> {
        let (w, h) = (rect.right - rect.left, rect.bottom - rect.top);
        let margin = MARGIN as usize;
        let page = Image::drawing(w as usize + margin, h as usize + margin);
        *PAGE.lock().unwrap() = Some((page, rect));
        *LOG.lock().unwrap() = Some(Log::default());
        let (tx, rx) = mpsc::channel();
        let thread = std::thread::spawn(move || {
            let window = unsafe { create(rect) };
            let opened = window.is_ok();
            let _ = tx.send(window.map(|h| h.0 as isize));
            if opened {
                unsafe { serve() };
            }
        });
        let window = rx.recv().context("the window's thread died")??;
        Ok(Self {
            window,
            thread: Some(thread),
        })
    }

    /// What arrived since the last call.
    pub fn take(&self) -> Log {
        let fingers = log().fingers.clone();
        let fresh = Log {
            fingers,
            ..Default::default()
        };
        std::mem::replace(&mut *log(), fresh)
    }

    pub fn foreign(&self) -> bool {
        log().foreign > 0
    }

    /// Pan the page, a step a frame.
    pub fn move_page(&self, on: bool) {
        MOVING.store(on, Relaxed);
    }

    /// Wipe the ink.
    pub fn clear(&self) {
        let window = HWND(self.window as *mut _);
        unsafe {
            let _ = InvalidateRect(Some(window), None, false);
        }
    }
}

impl Drop for Canvas {
    fn drop(&mut self) {
        MOVING.store(false, Relaxed);
        let window = HWND(self.window as *mut _);
        unsafe {
            let _ = PostMessageW(Some(window), WM_CLOSE, WPARAM(0), LPARAM(0));
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

struct Guard(MutexGuard<'static, Option<Log>>);

impl std::ops::Deref for Guard {
    type Target = Log;
    fn deref(&self) -> &Log {
        self.0.as_ref().expect("the canvas is open")
    }
}

impl std::ops::DerefMut for Guard {
    fn deref_mut(&mut self) -> &mut Log {
        self.0.as_mut().expect("the canvas is open")
    }
}

fn log() -> Guard {
    Guard(LOG.lock().unwrap_or_else(|e| e.into_inner()))
}

unsafe fn create(rect: Rect) -> Result<HWND> {
    unsafe {
        let instance = GetModuleHandleW(None)?.into();
        let class = WNDCLASSW {
            lpfnWndProc: Some(window_proc),
            hInstance: instance,
            lpszClassName: w!("OpenDisplaySelfTest"),
            hCursor: LoadCursorW(None, IDC_CROSS)?,
            ..Default::default()
        };
        RegisterClassW(&class);
        // Never takes the focus from what is open.
        let window = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
            class.lpszClassName,
            w!("OpenDisplay self-test"),
            WS_POPUP,
            rect.left,
            rect.top,
            rect.right - rect.left,
            rect.bottom - rect.top,
            None,
            None,
            Some(instance),
            None,
        )?;
        hear_devices(window)?;
        let _ = ShowWindow(window, SW_SHOWNOACTIVATE);
        Ok(window)
    }
}

/// Send `window` raw input. It names the device it came from; injected input
/// has none.
pub fn hear_devices(window: HWND) -> Result<()> {
    let device = |usage| RAWINPUTDEVICE {
        usUsagePage: 1,
        usUsage: usage,
        dwFlags: RIDEV_INPUTSINK,
        hwndTarget: window,
    };
    let devices = [device(2), device(6)];
    unsafe { RegisterRawInputDevices(&devices, size_of::<RAWINPUTDEVICE>() as u32)? };
    Ok(())
}

unsafe fn serve() {
    let mut message = MSG::default();
    unsafe {
        loop {
            if MOVING.load(Relaxed) {
                while PeekMessageW(&mut message, None, 0, 0, PM_REMOVE).as_bool() {
                    if message.message == WM_QUIT {
                        return;
                    }
                    DispatchMessageW(&message);
                }
                SHIFT.fetch_add(1, Relaxed);
                if let Ok(window) = FindWindowW(w!("OpenDisplaySelfTest"), None) {
                    let dc = GetDC(Some(window));
                    paint(dc);
                    ReleaseDC(Some(window), dc);
                }
                let _ = DwmFlush();
                continue;
            }
            // Wakes for `MOVING` too, which posts nothing.
            MsgWaitForMultipleObjectsEx(None, 20, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
            while PeekMessageW(&mut message, None, 0, 0, PM_REMOVE).as_bool() {
                if message.message == WM_QUIT {
                    return;
                }
                DispatchMessageW(&message);
            }
        }
    }
}

unsafe fn paint(dc: HDC) {
    let page = PAGE.lock().unwrap();
    let Some((page, rect)) = page.as_ref() else {
        return;
    };
    let (w, h) = (rect.right - rect.left, rect.bottom - rect.top);
    let bounce = |v: u32| {
        let v = v % (2 * MARGIN);
        v.min(2 * MARGIN - v) as i32
    };
    let shift = SHIFT.load(Relaxed);
    let info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: page.width as i32,
            biHeight: -(page.height as i32),
            biPlanes: 1,
            biBitCount: 32,
            ..Default::default()
        },
        ..Default::default()
    };
    unsafe {
        StretchDIBits(
            dc,
            0,
            0,
            w,
            h,
            bounce(shift * 11),
            bounce(shift * 5),
            w,
            h,
            Some(page.pixels.as_ptr().cast()),
            &info,
            DIB_RGB_COLORS,
            SRCCOPY,
        );
    }
}

/// Ink a 5x5 px piece around each point.
unsafe fn ink(window: HWND, points: &[(i32, i32)]) {
    unsafe {
        let dc = GetDC(Some(window));
        let brush = HBRUSH(GetStockObject(BLACK_BRUSH).0);
        for &(x, y) in points {
            let mut p = [POINT { x, y }];
            let _ = ScreenToClient(window, &mut p[0]);
            let r = RECT {
                left: p[0].x - 2,
                top: p[0].y - 2,
                right: p[0].x + 3,
                bottom: p[0].y + 3,
            };
            FillRect(dc, &r, brush);
        }
        let _ = GdiFlush();
        ReleaseDC(Some(window), dc);
    }
}

unsafe fn pointer(window: HWND, message: u32, id: u32) {
    let got = Instant::now();
    let mut kind = POINTER_INPUT_TYPE::default();
    unsafe {
        if GetPointerType(id, &mut kind).is_err() {
            return;
        }
        if kind == PT_PEN {
            // Windows merges samples that wait; the history has each one.
            let mut last = POINTER_PEN_INFO::default();
            if GetPointerPenInfo(id, &mut last).is_err() {
                return;
            }
            let mut count = last.pointerInfo.historyCount.max(1);
            let mut all = vec![POINTER_PEN_INFO::default(); count as usize];
            if GetPointerPenInfoHistory(id, &mut count, Some(all.as_mut_ptr())).is_err() {
                all = vec![last];
                count = 1;
            }
            all.truncate(count as usize);
            all.reverse(); // newest first
            let touching =
                |p: &&POINTER_PEN_INFO| p.pointerInfo.pointerFlags.contains(POINTER_FLAG_INCONTACT);
            let at = |p: &POINTER_PEN_INFO| {
                let at = p.pointerInfo.ptPixelLocation;
                (at.x, at.y)
            };
            let points: Vec<_> = all.iter().filter(touching).map(at).collect();
            ink(window, &points);
            let mut log = log();
            for info in all {
                if info
                    .pointerInfo
                    .pointerFlags
                    .contains(POINTER_FLAG_CANCELED)
                {
                    log.cancelled += 1;
                }
                log.pen.push(Pen {
                    at: at(&info),
                    got,
                    pressure: info.pressure,
                    tilt: (info.tiltX, info.tiltY),
                    rotation: info.rotation,
                    flags: info.penFlags,
                });
            }
            log.lifted += u32::from(message == WM_POINTERUP);
        } else if kind == PT_TOUCH {
            let mut info = POINTER_INFO::default();
            if GetPointerInfo(id, &mut info).is_err() {
                return;
            }
            let mut log = log();
            if info.pointerFlags.contains(POINTER_FLAG_CANCELED) {
                log.cancelled += 1;
            }
            if message == WM_POINTERUP {
                log.fingers.remove(&id);
                log.lifted += 1;
                return;
            }
            let at = info.ptPixelLocation;
            log.fingers.insert(id, (at.x, at.y));
            log.most_fingers = log.most_fingers.max(log.fingers.len());
            let two: Vec<_> = log.fingers.values().copied().collect();
            if let [a, b] = two[..] {
                let (dx, dy) = (f64::from(b.0 - a.0), f64::from(b.1 - a.1));
                log.pairs.push(Pair {
                    center: (f64::from(a.0 + b.0) / 2.0, f64::from(a.1 + b.1) / 2.0),
                    distance: dx.hypot(dy),
                    angle: dy.atan2(dx),
                });
            }
        }
    }
}

/// Whether raw input came from a device rather than from injection.
pub unsafe fn from_device(input: LPARAM) -> bool {
    let mut header = RAWINPUTHEADER::default();
    let mut size = size_of::<RAWINPUTHEADER>() as u32;
    let read = unsafe {
        GetRawInputData(
            HRAWINPUT(input.0 as *mut _),
            RID_HEADER,
            Some((&raw mut header).cast()),
            &mut size,
            size,
        )
    };
    read != u32::MAX && !header.hDevice.is_invalid()
}

extern "system" fn window_proc(window: HWND, message: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    unsafe {
        match message {
            // Not passed on, so no mouse messages are made of them.
            WM_POINTERDOWN | WM_POINTERUPDATE | WM_POINTERUP => {
                pointer(window, message, (w.0 & 0xffff) as u32);
                return LRESULT(0);
            }
            WM_INPUT if from_device(l) => log().foreign += 1,
            WM_PAINT => {
                let mut ps = PAINTSTRUCT::default();
                let dc = BeginPaint(window, &mut ps);
                paint(dc);
                let _ = EndPaint(window, &ps);
                return LRESULT(0);
            }
            WM_ERASEBKGND => return LRESULT(1),
            WM_DESTROY => {
                PostQuitMessage(0);
                return LRESULT(0);
            }
            _ => {}
        }
        DefWindowProcW(window, message, w, l)
    }
}
