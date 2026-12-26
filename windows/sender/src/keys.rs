//! The iPad's `action` messages (PROTOCOL.md 6.13) as Windows key strokes.

use windows::Win32::UI::Input::KeyboardAndMouse::*;

pub struct Stroke {
    pub key: VIRTUAL_KEY,
    pub modifiers: &'static [VIRTUAL_KEY],
}

/// `None` for names this sender does not know and for `rightClick`, which is
/// a mouse button.
pub fn stroke(action: &str) -> Option<Stroke> {
    const CTRL: &[VIRTUAL_KEY] = &[VK_CONTROL];
    let (key, modifiers): (VIRTUAL_KEY, &'static [VIRTUAL_KEY]) = match action {
        "undo" => (VK_Z, CTRL),
        "redo" => (VK_Y, CTRL),
        "pan" => (VK_SPACE, &[]),
        "eyedropper" | "option" => (VK_MENU, &[]),
        "shift" => (VK_SHIFT, &[]),
        "command" | "control" => (VK_CONTROL, &[]),
        "brushSmaller" => (VK_OEM_4, &[]),
        "brushLarger" => (VK_OEM_6, &[]),
        "brushTool" => (VK_B, &[]),
        "eraserTool" => (VK_E, &[]),
        "zoomIn" => (VK_OEM_PLUS, CTRL),
        "zoomOut" => (VK_OEM_MINUS, CTRL),
        "zoomFit" => (VK_0, CTRL),
        "deselect" => (VK_D, CTRL),
        "copy" => (VK_C, CTRL),
        "paste" => (VK_V, CTRL),
        "save" => (VK_S, CTRL),
        "delete" => (VK_DELETE, &[]),
        "escape" => (VK_ESCAPE, &[]),
        _ => return None,
    };
    Some(Stroke { key, modifiers })
}

/// Keys the iPad holds down, so a lost session lets go of them.
#[derive(Default)]
pub struct Keys {
    held: Vec<VIRTUAL_KEY>,
}

impl Keys {
    pub fn action(&mut self, name: &str, phase: &str) {
        let Some(s) = stroke(name) else { return };
        match phase {
            "tap" => {
                // A modifier already held stays held afterwards.
                let extra: Vec<_> = s
                    .modifiers
                    .iter()
                    .filter(|m| !self.held.contains(m))
                    .collect();
                extra.iter().for_each(|m| send(**m, true));
                send(s.key, true);
                send(s.key, false);
                extra.iter().rev().for_each(|m| send(**m, false));
            }
            "down" if !self.held.contains(&s.key) => {
                self.held.push(s.key);
                send(s.key, true);
            }
            "up" => {
                if let Some(i) = self.held.iter().position(|k| *k == s.key) {
                    self.held.remove(i);
                    send(s.key, false);
                }
            }
            _ => {}
        }
    }

    pub fn release(&mut self) {
        for key in self.held.drain(..) {
            send(key, false);
        }
    }
}

fn send(key: VIRTUAL_KEY, down: bool) {
    let input = INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: key,
                wScan: 0,
                dwFlags: if down {
                    KEYBD_EVENT_FLAGS(0)
                } else {
                    KEYEVENTF_KEYUP
                },
                time: 0,
                dwExtraInfo: 0,
            },
        },
    };
    unsafe { SendInput(&[input], size_of::<INPUT>() as i32) };
}
