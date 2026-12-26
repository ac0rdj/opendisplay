//! The iPad's `action` messages (PROTOCOL.md 6.13) as Windows key strokes.

use windows::Win32::UI::Input::KeyboardAndMouse::*;

use crate::apps::Profile;

/// Keys the iPad holds down, so a lost session lets go of them.
#[derive(Default)]
pub struct Keys {
    /// By the action that pressed it: the app in front, and so the key, may
    /// be another one by the time it is let go.
    held: Vec<(String, u16)>,
}

impl Keys {
    pub fn holds(&self, key: VIRTUAL_KEY) -> bool {
        self.held.iter().any(|(_, k)| *k == key.0)
    }

    pub fn action(&mut self, name: &str, phase: &str, app: &Profile) {
        if phase == "up" {
            return self.let_go(name);
        }
        let Some((key, modifiers)) = app.stroke(name) else {
            return;
        };
        match phase {
            "tap" => {
                // A modifier already held stays held afterwards.
                let extra: Vec<_> = modifiers
                    .iter()
                    .filter(|m| !self.holds(VIRTUAL_KEY(**m)))
                    .collect();
                extra.iter().for_each(|m| send(**m, true));
                send(key, true);
                send(key, false);
                extra.iter().rev().for_each(|m| send(**m, false));
            }
            "down" => self.hold(name, VIRTUAL_KEY(key)),
            _ => {}
        }
    }

    pub fn hold(&mut self, name: &str, key: VIRTUAL_KEY) {
        if !self.holds(key) {
            self.held.push((name.into(), key.0));
            send(key.0, true);
        }
    }

    pub fn let_go(&mut self, name: &str) {
        if let Some(i) = self.held.iter().position(|(n, _)| n == name) {
            send(self.held.remove(i).1, false);
        }
    }

    pub fn release(&mut self) {
        for (_, key) in self.held.drain(..) {
            send(key, false);
        }
    }
}

/// With the scan code a keyboard would send: apps that read raw input tell
/// the left Shift from the right one, and Delete from the number pad, by it.
pub fn send(key: u16, down: bool) {
    let scan = unsafe { MapVirtualKeyW(key.into(), MAPVK_VK_TO_VSC) } as u16;
    let mut flags = KEYBD_EVENT_FLAGS(0);
    if key == VK_DELETE.0 {
        flags |= KEYEVENTF_EXTENDEDKEY;
    }
    if !down {
        flags |= KEYEVENTF_KEYUP;
    }
    let input = INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(key),
                wScan: scan,
                dwFlags: flags,
                time: 0,
                dwExtraInfo: 0,
            },
        },
    };
    unsafe { SendInput(&[input], size_of::<INPUT>() as i32) };
}
