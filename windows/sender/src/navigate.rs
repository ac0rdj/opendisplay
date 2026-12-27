//! Fingers as the mouse of a 3D app: one orbits (middle button), two pan
//! (Shift and middle button) and zoom (Control and middle button), both in
//! every frame. A twist does nothing: it would roll the horizon. Tried in
//! Blender 5.2: it reads the modifier only as the button goes down, and one
//! drag does one thing, so a pan that also zooms is a row of short drags.

use std::time::{Duration, Instant};

use crate::playback::Points;

/// Travel that makes a touch a drag, in screen pixels.
const SLOP: f64 = 8.0;
/// A finger lifted sooner, without a drag, clicks.
const TAP: Duration = Duration::from_millis(400);
/// A finger that stays when the other lifts orbits after this long: the two
/// rarely lift at once.
const STAYS: Duration = Duration::from_millis(120);
/// Spread, as a natural logarithm, that starts a zoom: fingers that only pan
/// do not keep their distance. Recorded pans stay under it at first, and a
/// pinch that is meant passes it within a tenth of a second.
const SPREADS: f64 = 0.06;
/// The least height to zoom with.
const REACH: f64 = 150.0;

type Point = (f64, f64);
type Pixel = (i32, i32);

/// What the mouse and keyboard do, in order.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Do {
    /// Put the pointer on a pixel.
    To(Pixel),
    /// From where it is: the app may have moved it during a drag.
    By(Pixel),
    Middle(bool),
    Shift(bool),
    Control(bool),
    Click,
}

#[derive(Default)]
enum State {
    #[default]
    Idle,
    One {
        id: u32,
        from: Point,
        /// Where the pointer is.
        at: Pixel,
        since: Instant,
        drags: bool,
        /// It never lifted from a gesture of two: no click.
        stayed: bool,
    },
    Two {
        ids: (u32, u32),
        from: Point,
        at: Pixel,
        /// The distance that is zoomed to.
        spread: f64,
        /// The button is down for a pan.
        drags: bool,
        pans: bool,
        zooms: bool,
    },
    /// Fingers still down that no longer mean anything.
    Over,
}

#[derive(Default)]
pub struct Navigator {
    state: State,
}

fn away(a: Point, b: Point) -> f64 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn middle(a: Point, b: Point) -> Point {
    ((a.0 + b.0) / 2.0, (a.1 + b.1) / 2.0)
}

/// Whole pixels. What is left over is not lost: the next step is counted
/// from here.
fn pixel(p: Point) -> Pixel {
    (p.0.round() as i32, p.1.round() as i32)
}

impl Navigator {
    pub fn is_idle(&self) -> bool {
        matches!(self.state, State::Idle)
    }

    /// `down` is every finger on the glass now, in screen pixels. `reach`
    /// says how far below the top of the app's view a pixel is: Blender
    /// zooms by the share of that the pointer moves.
    pub fn update(&mut self, down: &Points, now: Instant, reach: impl Fn(Pixel) -> f64) -> Vec<Do> {
        let mut out = Vec::new();
        if down.is_empty() {
            if let State::One {
                from,
                since,
                drags: false,
                stayed: false,
                ..
            } = self.state
                && now.duration_since(since) < TAP
            {
                out.extend([Do::To(pixel(from)), Do::Click]);
            }
            out.append(&mut self.stop());
            self.state = State::Idle;
            return out;
        }
        let mut fingers = down.iter().map(|(id, p)| (*id, *p));
        let first = fingers.next().expect("a finger is down");
        let second = fingers.next();
        let one = |stayed| State::One {
            id: first.0,
            from: first.1,
            at: pixel(first.1),
            since: now,
            drags: false,
            stayed,
        };
        // A second finger turns an orbit into a pan and zoom.
        if let (State::Idle | State::One { .. }, Some(second)) = (&self.state, second) {
            out.append(&mut self.stop());
            let at = middle(first.1, second.1);
            self.state = State::Two {
                ids: (first.0, second.0),
                from: at,
                at: pixel(at),
                spread: away(first.1, second.1).max(1.0),
                drags: false,
                pans: false,
                zooms: false,
            };
            return out;
        }
        match &mut self.state {
            State::Idle => self.state = one(false),
            State::One {
                id,
                from,
                at,
                since,
                drags,
                stayed,
            } => {
                let Some(&p) = down.get(id) else {
                    return self.cancel();
                };
                let to = pixel(p);
                if *drags {
                    if to != *at {
                        out.push(Do::By((to.0 - at.0, to.1 - at.1)));
                    }
                    *at = to;
                } else if *stayed && now.duration_since(*since) < STAYS {
                    *from = p;
                } else if away(*from, p) > SLOP {
                    out.extend([Do::To(to), Do::Middle(true)]);
                    (*at, *drags) = (to, true);
                }
            }
            State::Two {
                ids,
                from,
                at,
                spread,
                drags,
                pans,
                zooms,
            } => {
                // One lifted: the other goes on alone.
                let (Some(&a), Some(&b)) = (down.get(&ids.0), down.get(&ids.1)) else {
                    out.append(&mut self.stop());
                    self.state = one(true);
                    return out;
                };
                let center = middle(a, b);
                let to = pixel(center);
                let wide = away(a, b).max(1.0);
                if !*pans && away(*from, center) > SLOP {
                    (*pans, *at) = (true, to);
                }
                if !*zooms && (wide / *spread).ln().abs() > SPREADS {
                    (*zooms, *spread) = (true, wide);
                }
                if *pans && to != *at {
                    if !std::mem::replace(drags, true) {
                        out.extend([
                            Do::To(*at),
                            Do::Shift(true),
                            Do::Middle(true),
                            Do::Shift(false),
                        ]);
                    }
                    out.push(Do::By((to.0 - at.0, to.1 - at.1)));
                    *at = to;
                }
                if *zooms {
                    // The view's distance goes by twice the share of the
                    // height the pointer moves.
                    let height = reach(to).max(REACH);
                    let up = (height * (1.0 - *spread / wide) / 2.0).round();
                    let up = up.clamp(-height / 3.0, height / 3.0).trunc();
                    if up != 0.0 {
                        if std::mem::take(drags) {
                            out.push(Do::Middle(false));
                        }
                        out.extend([
                            Do::To(to),
                            Do::Control(true),
                            Do::Middle(true),
                            Do::Control(false),
                            Do::By((0, -(up as i32))),
                            Do::Middle(false),
                        ]);
                        // Up to here; the rest of a pixel comes later.
                        *spread /= 1.0 - 2.0 * up / height;
                    }
                }
            }
            State::Over => {}
        }
        out
    }

    /// End the gesture now (the pen came down, the session ends). Its fingers
    /// mean nothing until they are all lifted.
    pub fn cancel(&mut self) -> Vec<Do> {
        let out = self.stop();
        if !self.is_idle() {
            self.state = State::Over;
        }
        out
    }

    /// Let go of the button.
    fn stop(&mut self) -> Vec<Do> {
        let (State::One { drags, .. } | State::Two { drags, .. }) = &mut self.state else {
            return Vec::new();
        };
        if std::mem::take(drags) {
            vec![Do::Middle(false)]
        } else {
            Vec::new()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Hand(Navigator, Instant);

    impl Hand {
        fn new() -> Self {
            Self(Navigator::default(), Instant::now())
        }
        /// 16 ms later, these fingers are down, 600 px below the top.
        fn at(&mut self, points: &[(u32, f64, f64)]) -> Vec<Do> {
            self.1 += Duration::from_millis(16);
            let down = points.iter().map(|&(id, x, y)| (id, (x, y))).collect();
            self.0.update(&down, self.1, |_| 600.0)
        }
    }

    /// What Blender makes of it: the pan in pixels and the view's distance.
    fn view(all: &[Do]) -> (Pixel, f64) {
        let (mut shift, mut control, mut drag) = (false, false, None);
        let (mut pan, mut distance) = ((0, 0), 1.0);
        for d in all {
            match *d {
                Do::Middle(true) => {
                    assert!(drag.is_none() && shift != control, "{all:?}");
                    drag = Some(control);
                }
                Do::Middle(false) => assert!(drag.take().is_some(), "{all:?}"),
                Do::Shift(on) => shift = on,
                Do::Control(on) => control = on,
                Do::By((x, y)) => match drag.expect("a move without the button") {
                    false => pan = (pan.0 + x, pan.1 + y),
                    true => distance *= 1.0 + 2.0 * f64::from(y) / 600.0,
                },
                Do::To(_) | Do::Click => assert!(drag.is_none(), "{all:?}"),
            }
        }
        assert!(!shift && !control && drag.is_none(), "still held: {all:?}");
        (pan, distance)
    }

    #[test]
    fn one_finger_orbits() {
        let mut h = Hand::new();
        assert_eq!(h.at(&[(1, 100.0, 100.0)]), []);
        assert_eq!(h.at(&[(1, 104.0, 100.0)]), [], "not a drag yet");
        let start = [Do::To((110, 100)), Do::Middle(true)];
        assert_eq!(h.at(&[(1, 110.0, 100.0)]), start);
        assert_eq!(h.at(&[(1, 115.0, 98.0)]), [Do::By((5, -2))]);
        assert_eq!(h.at(&[]), [Do::Middle(false)]);
        assert!(h.0.is_idle());
    }

    #[test]
    fn a_slow_drag_loses_no_part_of_a_pixel() {
        let mut h = Hand::new();
        h.at(&[(1, 0.0, 0.0)]);
        h.at(&[(1, 20.0, 0.0)]);
        let mut x = 0;
        for i in 1..=100 {
            for d in h.at(&[(1, 20.0 + 0.5 * f64::from(i), 0.0)]) {
                let Do::By((dx, 0)) = d else { panic!("{d:?}") };
                assert_eq!(dx, 1);
                x += dx;
            }
        }
        assert_eq!(x, 50);
    }

    #[test]
    fn a_tap_clicks_and_a_rest_does_not() {
        let mut h = Hand::new();
        h.at(&[(1, 50.0, 60.0)]);
        assert_eq!(h.at(&[]), [Do::To((50, 60)), Do::Click]);
        h.at(&[(1, 50.0, 60.0)]);
        h.1 += TAP;
        assert_eq!(h.at(&[]), []);
    }

    #[test]
    fn a_pan_is_one_drag() {
        let mut h = Hand::new();
        let mut all = Vec::new();
        for i in 0..=50 {
            let x = 100.0 + 4.0 * f64::from(i);
            // The fingers do not keep their distance quite.
            let near = f64::from(i % 3);
            all.extend(h.at(&[(1, x, 100.0), (2, x + 200.0 + near, 100.0)]));
        }
        all.extend(h.at(&[]));
        let ((x, y), distance) = view(&all);
        assert!((185..=195).contains(&x) && y == 0, "{x},{y}");
        assert_eq!(distance, 1.0);
        assert_eq!(all.iter().filter(|d| **d == Do::Middle(true)).count(), 1);
    }

    #[test]
    fn pan_and_zoom_go_on_in_every_frame() {
        let mut h = Hand::new();
        let mut all = Vec::new();
        for i in 0..=100 {
            // Twice the distance, while the hand travels 200 px.
            let (c, r) = (400.0 + f64::from(i) * 2.0, 100.0 + f64::from(i));
            let now = h.at(&[(1, c - r, 300.0), (2, c + r, 300.0)]);
            if i > 8 {
                assert!(now.contains(&Do::Shift(true)), "{i}: {now:?}");
                assert!(now.contains(&Do::Control(true)), "{i}: {now:?}");
            }
            all.extend(now);
        }
        all.extend(h.at(&[]));
        let ((x, _), distance) = view(&all);
        assert!((185..=195).contains(&x), "panned {x} of 200 px");
        assert!((0.48..0.55).contains(&distance), "{distance}");
    }

    #[test]
    fn the_hand_changes_its_mind() {
        let mut h = Hand::new();
        let mut all = Vec::new();
        let mut go = |c: f64, r: f64| all.extend(h.at(&[(1, c - r, 0.0), (2, c + r, 0.0)]));
        (0..=20).for_each(|i| go(500.0 + 5.0 * f64::from(i), 100.0));
        (0..=20).for_each(|i| go(600.0, 100.0 + 5.0 * f64::from(i)));
        (0..=20).for_each(|i| go(600.0 - 5.0 * f64::from(i), 200.0));
        (0..=20).for_each(|i| go(500.0, 200.0 - 5.0 * f64::from(i)));
        all.extend(h.at(&[]));
        let ((x, _), distance) = view(&all);
        assert!((-15..=15).contains(&x), "{x}");
        assert!((0.9..1.1).contains(&distance), "{distance}");
    }

    #[test]
    fn a_twist_does_nothing() {
        let mut h = Hand::new();
        let mut all = Vec::new();
        for i in 0..=90 {
            let (s, c) = f64::from(i).to_radians().sin_cos();
            let (dx, dy) = (150.0 * c, 150.0 * s);
            all.extend(h.at(&[(1, 500.0 - dx, 500.0 - dy), (2, 500.0 + dx, 500.0 + dy)]));
        }
        all.extend(h.at(&[]));
        assert_eq!(all, []);
    }

    #[test]
    fn the_finger_that_stays_orbits_and_does_not_click() {
        let mut h = Hand::new();
        h.at(&[(1, 100.0, 100.0), (2, 300.0, 100.0)]);
        h.at(&[(1, 120.0, 100.0), (2, 320.0, 100.0)]);
        assert_eq!(h.at(&[(1, 124.0, 100.0), (2, 324.0, 100.0)]).len(), 5);
        assert_eq!(h.at(&[(2, 324.0, 100.0)]), [Do::Middle(false)]);
        // It lifts a moment after the first: nothing.
        assert_eq!(h.at(&[(2, 340.0, 100.0)]), []);
        h.1 += STAYS;
        assert_eq!(h.at(&[(2, 341.0, 100.0)]), []);
        let start = [Do::To((360, 100)), Do::Middle(true)];
        assert_eq!(h.at(&[(2, 360.0, 100.0)]), start);
        // And back to two.
        let both = [(2, 360.0, 100.0), (3, 500.0, 100.0)];
        assert_eq!(h.at(&both), [Do::Middle(false)]);
        h.at(&[(3, 500.0, 100.0)]);
        assert_eq!(h.at(&[]), []);
    }

    #[test]
    fn the_pen_ends_it_until_the_hand_lifts() {
        let mut h = Hand::new();
        h.at(&[(1, 100.0, 100.0)]);
        h.at(&[(1, 130.0, 100.0)]);
        assert_eq!(h.0.cancel(), [Do::Middle(false)]);
        assert_eq!(h.at(&[(1, 190.0, 100.0)]), []);
        assert_eq!(h.at(&[(1, 190.0, 100.0), (2, 290.0, 100.0)]), []);
        assert_eq!(h.at(&[]), []);
        assert!(h.0.is_idle());
    }
}
