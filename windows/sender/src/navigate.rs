//! Fingers as the mouse of a 3D app: one orbits (middle button), two pan
//! (Shift and middle button) and zoom (wheel). A twist does nothing: it would
//! roll the horizon. Tried in Blender 5.2: it reads Shift only as the button
//! goes down, and ignores the wheel while a drag runs.

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

/// Travel that makes a touch a drag, in screen pixels.
const SLOP: f64 = 8.0;
/// A finger lifted sooner, without a drag, clicks.
const TAP: Duration = Duration::from_millis(400);
/// What one wheel notch zooms in Blender.
const NOTCH: f64 = 1.2;
/// Notches of spread before one is sent. Over a half, so a finger that
/// trembles between two does not zoom to and fro.
const NOTCH_AT: f64 = 0.6;

type Point = (f64, f64);

/// What the mouse and keyboard do, in order.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Do {
    /// Put the pointer on a pixel.
    To(Point),
    /// From where it is: the app may have moved it during a drag.
    By(Point),
    Middle(bool),
    Shift(bool),
    Wheel(i32),
    Click,
}

#[derive(Default)]
enum State {
    #[default]
    Idle,
    One {
        id: u32,
        from: Point,
        at: Point,
        since: Instant,
        drags: bool,
    },
    Two {
        ids: (u32, u32),
        /// Where a pan is counted from, until it runs.
        from: Point,
        at: Point,
        spread: f64,
        notches: i32,
        drags: bool,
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

impl Navigator {
    pub fn is_idle(&self) -> bool {
        matches!(self.state, State::Idle)
    }

    /// `down` is every finger on the glass now, in screen pixels.
    pub fn update(&mut self, down: &BTreeMap<u32, Point>, now: Instant) -> Vec<Do> {
        let mut out = Vec::new();
        if down.is_empty() {
            if let State::One {
                from,
                since,
                drags: false,
                ..
            } = self.state
                && now.duration_since(since) < TAP
            {
                out.extend([Do::To(from), Do::Click]);
            }
            out.append(&mut self.stop());
            self.state = State::Idle;
            return out;
        }
        let mut fingers = down.iter().map(|(id, p)| (*id, *p));
        let first = fingers.next().expect("a finger is down");
        let second = fingers.next();
        // A second finger turns an orbit into a pan and zoom.
        if let (State::Idle | State::One { .. }, Some(second)) = (&self.state, second) {
            out.append(&mut self.stop());
            let at = middle(first.1, second.1);
            self.state = State::Two {
                ids: (first.0, second.0),
                from: at,
                at,
                spread: away(first.1, second.1).max(1.0),
                notches: 0,
                drags: false,
            };
            return out;
        }
        match &mut self.state {
            State::Idle => {
                self.state = State::One {
                    id: first.0,
                    from: first.1,
                    at: first.1,
                    since: now,
                    drags: false,
                };
            }
            State::One {
                id,
                from,
                at,
                drags,
                ..
            } => match down.get(id) {
                Some(&p) if *drags => {
                    out.push(Do::By((p.0 - at.0, p.1 - at.1)));
                    *at = p;
                }
                Some(&p) if away(*from, p) > SLOP => {
                    out.extend([Do::To(p), Do::Middle(true)]);
                    (*at, *drags) = (p, true);
                }
                Some(_) => {}
                None => return self.cancel(),
            },
            State::Two {
                ids,
                from,
                at,
                spread,
                notches,
                drags,
            } => {
                // One lifted: the other must not start to orbit.
                let (Some(&a), Some(&b)) = (down.get(&ids.0), down.get(&ids.1)) else {
                    return self.cancel();
                };
                let center = middle(a, b);
                let zoomed = (away(a, b).max(1.0) / *spread).ln() / NOTCH.ln();
                let ahead = zoomed - f64::from(*notches);
                if ahead.abs() >= NOTCH_AT {
                    // The wheel is not heard during a drag.
                    if std::mem::take(drags) {
                        out.push(Do::Middle(false));
                    } else {
                        out.push(Do::To(center));
                    }
                    let step = (ahead.abs() + 1.0 - NOTCH_AT) as i32 * ahead.signum() as i32;
                    out.push(Do::Wheel(step));
                    *notches += step;
                    // The drag goes on at once, without the slop.
                    *from = (f64::MAX, f64::MAX);
                } else if *drags {
                    out.push(Do::By((center.0 - at.0, center.1 - at.1)));
                } else if away(*from, center) > SLOP && center != *at {
                    // From the last point, so no travel is lost.
                    let start = if from.0 == f64::MAX { *at } else { center };
                    out.extend([
                        Do::To(start),
                        Do::Shift(true),
                        Do::Middle(true),
                        Do::Shift(false),
                    ]);
                    if start != center {
                        out.push(Do::By((center.0 - start.0, center.1 - start.1)));
                    }
                    *drags = true;
                }
                *at = center;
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
        /// 8 ms later, these fingers are down.
        fn at(&mut self, points: &[(u32, f64, f64)]) -> Vec<Do> {
            self.1 += Duration::from_millis(8);
            let down = points.iter().map(|&(id, x, y)| (id, (x, y))).collect();
            self.0.update(&down, self.1)
        }
    }

    fn balanced(all: &[Do]) {
        let (mut middle, mut shift) = (false, false);
        for d in all {
            match d {
                Do::Middle(on) => {
                    assert_ne!(*on, middle, "{all:?}");
                    middle = *on;
                }
                Do::Shift(on) => shift = *on,
                Do::Wheel(_) => assert!(!middle, "the wheel is lost in a drag"),
                _ => {}
            }
        }
        assert!(!middle && !shift, "something stays held: {all:?}");
    }

    #[test]
    fn one_finger_orbits() {
        let mut h = Hand::new();
        assert_eq!(h.at(&[(1, 100.0, 100.0)]), []);
        assert_eq!(h.at(&[(1, 104.0, 100.0)]), [], "not a drag yet");
        let start = [Do::To((110.0, 100.0)), Do::Middle(true)];
        assert_eq!(h.at(&[(1, 110.0, 100.0)]), start);
        assert_eq!(h.at(&[(1, 115.0, 98.0)]), [Do::By((5.0, -2.0))]);
        assert_eq!(h.at(&[]), [Do::Middle(false)]);
        assert!(h.0.is_idle());
    }

    #[test]
    fn a_tap_clicks_and_a_rest_does_not() {
        let mut h = Hand::new();
        h.at(&[(1, 50.0, 60.0)]);
        assert_eq!(h.at(&[]), [Do::To((50.0, 60.0)), Do::Click]);
        h.at(&[(1, 50.0, 60.0)]);
        h.1 += TAP;
        assert_eq!(h.at(&[]), []);
    }

    #[test]
    fn two_fingers_pan_with_shift_only_at_the_press() {
        let mut h = Hand::new();
        h.at(&[(1, 100.0, 100.0), (2, 300.0, 100.0)]);
        let start = [
            Do::To((210.0, 100.0)),
            Do::Shift(true),
            Do::Middle(true),
            Do::Shift(false),
        ];
        assert_eq!(h.at(&[(1, 110.0, 100.0), (2, 310.0, 100.0)]), start);
        let on = h.at(&[(1, 113.0, 104.0), (2, 313.0, 104.0)]);
        assert_eq!(on, [Do::By((3.0, 4.0))]);
        assert_eq!(h.at(&[(2, 313.0, 104.0)]), [Do::Middle(false)]);
        // The finger that stays does not orbit.
        assert_eq!(h.at(&[(2, 400.0, 104.0)]), []);
        assert_eq!(h.at(&[]), []);
    }

    #[test]
    fn a_pinch_zooms_as_far_as_the_fingers_spread() {
        let mut h = Hand::new();
        let mut all = Vec::new();
        for i in 0..=100 {
            // Twice the distance, while the hand travels 200 px.
            let (c, r) = (400.0 + f64::from(i) * 2.0, 100.0 + f64::from(i));
            all.extend(h.at(&[(1, c - r, 300.0), (2, c + r, 300.0)]));
        }
        all.extend(h.at(&[]));
        balanced(&all);
        let notches: i32 = all
            .iter()
            .map(|d| if let Do::Wheel(n) = d { *n } else { 0 })
            .sum();
        assert_eq!(notches, 4, "1.2^4 is 2.07");
        let pan: f64 = all
            .iter()
            .map(|d| if let Do::By((x, _)) = d { *x } else { 0.0 })
            .sum();
        assert!((pan - 200.0).abs() < 25.0, "panned {pan} of 200 px");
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
    fn a_second_finger_ends_the_orbit() {
        let mut h = Hand::new();
        let mut all = h.at(&[(1, 100.0, 100.0)]);
        all.extend(h.at(&[(1, 130.0, 100.0)]));
        all.extend(h.at(&[(1, 130.0, 100.0), (2, 330.0, 100.0)]));
        assert_eq!(all.last(), Some(&Do::Middle(false)));
        all.extend(h.at(&[]));
        balanced(&all);
        assert!(!all.contains(&Do::Click));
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
