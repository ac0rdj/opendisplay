//! Which app is in front, or under a finger.

use windows::Win32::Foundation::{CloseHandle, HWND, POINT};
use windows::Win32::System::Threading::{
    OpenProcess, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetForegroundWindow, GetWindowThreadProcessId, WindowFromPoint,
};
use windows::core::PWSTR;

use crate::apps::{self, Profile};

pub fn profile() -> &'static Profile {
    of(unsafe { GetForegroundWindow() })
}

pub fn profile_at(x: i32, y: i32) -> &'static Profile {
    of(unsafe { WindowFromPoint(POINT { x, y }) })
}

fn of(window: HWND) -> &'static Profile {
    apps::of(&program(window).unwrap_or_default())
}

/// The path of the program a window belongs to.
fn program(window: HWND) -> Option<String> {
    let mut id = 0;
    unsafe {
        GetWindowThreadProcessId(window, Some(&mut id));
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, id).ok()?;
        let mut path = [0u16; 1024];
        let mut length = path.len() as u32;
        let named = QueryFullProcessImageNameW(
            process,
            PROCESS_NAME_WIN32,
            PWSTR(path.as_mut_ptr()),
            &mut length,
        );
        let _ = CloseHandle(process);
        named.ok()?;
        Some(String::from_utf16_lossy(&path[..length as usize]))
    }
}
