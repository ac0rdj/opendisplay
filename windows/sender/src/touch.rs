//! The iPad's raw fingers (`touches`, PROTOCOL.md 6.1) as Windows touch
//! contacts, so a drawing app pans, zooms and turns with its own gestures.

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use serde_json::Value;
use tracing::{debug, warn};
use windows::Win32::Foundation::POINT;
use windows::Win32::UI::Controls::{
    CreateSyntheticPointerDevice, DestroySyntheticPointerDevice, HSYNTHETICPOINTERDEVICE,
    POINTER_FEEDBACK_NONE, POINTER_TYPE_INFO, POINTER_TYPE_INFO_0,
};
use windows::Win32::UI::Input::Pointer::*;
use windows::Win32::UI::WindowsAndMessaging::PT_TOUCH;

const MAX_CONTACTS: usize = 10;

/// Windows cancels an injected contact that is not updated for a while, and a
/// receiver sends nothing for one that holds still: it is repeated this often.
pub const REPEAT: Duration = Duration::from_millis(50);

/// The fingers down after a message, by id: normalized positions.
pub fn points(raw: &Value) -> BTreeMap<u32, (f64, f64)> {
    let list = raw.get("points").and_then(Value::as_array);
    list.into_iter()
        .flatten()
        .filter_map(|p| {
            let id = u32::try_from(p.get("id")?.as_u64()?).ok()?;
            let (x, y) = (p.get("x")?.as_f64()?, p.get("y")?.as_f64()?);
            Some((id, (x, y)))
        })
        .take(MAX_CONTACTS)
        .collect()
}

#[derive(Default)]
pub struct Fingers {
    device: Option<HSYNTHETICPOINTERDEVICE>,
    tried: bool,
    down: BTreeMap<u32, POINT>,
    injected: Option<Instant>,
}

impl Fingers {
    /// `now` is every finger still down. Windows wants each contact in each
    /// call: new ones as down, known ones as update, missing ones as up.
    pub fn update(&mut self, now: BTreeMap<u32, POINT>, cancelled: bool) {
        let mut contacts = Vec::new();
        for (id, at) in &now {
            let flag = if self.down.contains_key(id) {
                POINTER_FLAG_UPDATE
            } else {
                POINTER_FLAG_DOWN
            };
            contacts.push(contact(
                *id,
                *at,
                flag | POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT,
            ));
        }
        for (id, at) in self.down.iter().filter(|(id, _)| !now.contains_key(id)) {
            let cancel = if cancelled {
                POINTER_FLAG_CANCELED
            } else {
                POINTER_FLAG_NONE
            };
            contacts.push(contact(*id, *at, POINTER_FLAG_UP | cancel));
        }
        contacts.truncate(MAX_CONTACTS);
        self.down = now;
        if contacts.is_empty() {
            return;
        }
        if !self.tried {
            self.tried = true;
            match unsafe {
                CreateSyntheticPointerDevice(PT_TOUCH, MAX_CONTACTS as u32, POINTER_FEEDBACK_NONE)
            } {
                Ok(d) => self.device = Some(d),
                Err(e) => warn!("no synthetic touch: {e}"),
            }
        }
        self.injected = Some(Instant::now());
        if let Some(d) = self.device
            && let Err(e) = unsafe { InjectSyntheticPointerInput(d, &contacts) }
        {
            debug!("touch injection failed: {e}");
        }
    }

    pub fn held(&self) -> bool {
        !self.down.is_empty()
    }

    /// Keep fingers that hold still down (`REPEAT`).
    pub fn repeat(&mut self) {
        if self.held() && self.injected.is_none_or(|t| t.elapsed() >= REPEAT) {
            self.update(self.down.clone(), false);
        }
    }

    pub fn release(&mut self) {
        self.update(BTreeMap::new(), true);
    }
}

/// The device belongs to the process, not to a thread.
unsafe impl Send for Fingers {}

impl Drop for Fingers {
    fn drop(&mut self) {
        self.release();
        if let Some(d) = self.device.take() {
            unsafe { DestroySyntheticPointerDevice(d) };
        }
    }
}

fn contact(id: u32, at: POINT, flags: POINTER_FLAGS) -> POINTER_TYPE_INFO {
    POINTER_TYPE_INFO {
        r#type: PT_TOUCH,
        Anonymous: POINTER_TYPE_INFO_0 {
            touchInfo: POINTER_TOUCH_INFO {
                pointerInfo: POINTER_INFO {
                    pointerType: PT_TOUCH,
                    pointerId: id,
                    pointerFlags: flags,
                    ptPixelLocation: at,
                    ..Default::default()
                },
                ..Default::default()
            },
        },
    }
}
