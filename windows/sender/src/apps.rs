//! What the app in front expects from fingers, eraser and shortcuts
//! (PROTOCOL.md §6.13). Drawing apps take real touch; 3D apps do not.

/// A key, and the modifiers around it, as Win32 virtual-key codes.
pub type Stroke = (u16, &'static [u16]);

const SHIFT: u16 = 0x10;
const CTRL: u16 = 0x11;
const ALT: u16 = 0x12;

#[derive(Debug, PartialEq)]
pub struct Profile {
    /// One finger orbits, two pan and zoom, by mouse (`navigate`). The app
    /// would take a real touch for the left button, and paint.
    pub navigates: bool,
    /// The app does not hear of the eraser, but carves with Control held.
    pub erases_with_control: bool,
    /// Whether the receiver may draw a pen line ahead of the app's own. On a
    /// 3D model it would run past the edge.
    pub instant_ink: bool,
    /// Shortcuts that differ from the usual ones; `None` where the usual key
    /// does something else.
    keys: &'static [(&'static str, Option<Stroke>)],
    /// The buttons worth having on the receiver; empty for its own.
    pub strip: &'static [&'static str],
}

pub static STANDARD: Profile = Profile {
    navigates: false,
    erases_with_control: false,
    instant_ink: true,
    keys: &[],
    strip: &[],
};

pub static BLENDER: Profile = Profile {
    navigates: true,
    erases_with_control: true,
    instant_ink: false,
    keys: &[
        ("redo", Some((b'Z' as u16, &[CTRL, SHIFT]))),
        ("deselect", Some((b'A' as u16, &[ALT]))),
        // The number pad's plus, minus and point. View Selected: when
        // sculpting, the last stroke becomes the centre to orbit.
        ("zoomIn", Some((0x6b, &[]))),
        ("zoomOut", Some((0x6d, &[]))),
        ("zoomFit", Some((0x6e, &[]))),
        // Space plays the timeline; B and E are other tools.
        ("pan", None),
        ("eyedropper", None),
        ("brushTool", None),
        ("eraserTool", None),
    ],
    // Shift smooths, Control carves in instead of building up.
    strip: &[
        "undo",
        "redo",
        "shift",
        "control",
        "brushLarger",
        "brushSmaller",
        "zoomFit",
    ],
};

/// The profile for a program's path.
pub fn of(program: &str) -> &'static Profile {
    let name = program.rsplit(['\\', '/']).next().unwrap_or(program);
    if name.eq_ignore_ascii_case("blender.exe") {
        &BLENDER
    } else {
        &STANDARD
    }
}

impl Profile {
    /// `None` for names this sender does not know, those that do something
    /// else in this app, and `rightClick`, which is a mouse button.
    pub fn stroke(&self, action: &str) -> Option<Stroke> {
        if let Some((_, own)) = self.keys.iter().find(|(name, _)| *name == action) {
            return *own;
        }
        let letter = |c: u8| u16::from(c);
        Some(match action {
            "undo" => (letter(b'Z'), &[CTRL]),
            "redo" => (letter(b'Y'), &[CTRL]),
            "pan" => (0x20, &[]),
            "eyedropper" | "option" => (ALT, &[]),
            "shift" => (SHIFT, &[]),
            "command" | "control" => (CTRL, &[]),
            // The square brackets of a US keyboard.
            "brushSmaller" => (0xdb, &[]),
            "brushLarger" => (0xdd, &[]),
            "brushTool" => (letter(b'B'), &[]),
            "eraserTool" => (letter(b'E'), &[]),
            "zoomIn" => (0xbb, &[CTRL]),
            "zoomOut" => (0xbd, &[CTRL]),
            "zoomFit" => (letter(b'0'), &[CTRL]),
            "deselect" => (letter(b'D'), &[CTRL]),
            "copy" => (letter(b'C'), &[CTRL]),
            "paste" => (letter(b'V'), &[CTRL]),
            "save" => (letter(b'S'), &[CTRL]),
            "delete" => (0x2e, &[]),
            "escape" => (0x1b, &[]),
            _ => return None,
        })
    }

    /// The `strip` message that tells a receiver about this app.
    pub fn message(&self) -> String {
        serde_json::json!({"type": "strip", "actions": self.strip, "ink": self.instant_ink})
            .to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blender_is_known_by_its_program() {
        let path = r"C:\Program Files\Blender Foundation\Blender 5.2\Blender.exe";
        assert_eq!(of(path), &BLENDER);
        assert_eq!(of(r"C:\x\CLIPStudioPaint.exe"), &STANDARD);
        assert_eq!(of(r"C:\blender.exe\notes.exe"), &STANDARD);
        assert_eq!(of(""), &STANDARD);
    }

    #[test]
    fn blender_gets_its_own_keys() {
        // Space would play the timeline.
        assert_eq!(BLENDER.stroke("pan"), None);
        assert_eq!(BLENDER.stroke("undo"), STANDARD.stroke("undo"));
        assert_eq!(BLENDER.stroke("redo"), Some((0x5a, &[CTRL, SHIFT][..])));
        assert_eq!(STANDARD.stroke("redo"), Some((0x59, &[CTRL][..])));
        assert!(BLENDER.strip.iter().all(|a| BLENDER.stroke(a).is_some()));
        assert_eq!(STANDARD.stroke("rightClick"), None);
    }

    #[test]
    fn the_message_names_buttons_and_ink() {
        let v: serde_json::Value = serde_json::from_str(&BLENDER.message()).unwrap();
        assert_eq!((&v["type"], &v["ink"]), (&"strip".into(), &false.into()));
        assert_eq!(v["actions"][3], "control");
        let v: serde_json::Value = serde_json::from_str(&STANDARD.message()).unwrap();
        assert_eq!(v["actions"], serde_json::json!([]));
        assert_eq!(v["ink"], true);
    }
}
