//! Evens out a receiver's fingers. They arrive about 60 times a second, but
//! not in step with the screen: an app that moves with them gets none for
//! one frame and two for the next, and the picture stutters. Played back a
//! little late instead, there is a position for every frame.

use std::collections::{BTreeMap, VecDeque};
use std::time::{Duration, Instant};

/// Every finger down, by id.
pub type Points = BTreeMap<u32, (f64, f64)>;

/// How far behind the fingers are shown. Longer than the time between two
/// messages, so there always is a later one to move towards.
const DELAY: Duration = Duration::from_millis(18);
/// The usual time between messages, and the longest one while they move: a
/// finger that rests sends none.
const STEP: Duration = Duration::from_millis(17);
const REST: Duration = Duration::from_millis(28);

#[derive(Default)]
pub struct Playback {
    /// What is still to come, by when it happened.
    ahead: VecDeque<(Instant, Points)>,
    /// The last one passed.
    from: Option<(Instant, Points)>,
    /// The last that was given out.
    shown: Points,
    /// The receiver's clock (ms) and ours at one moment.
    clock: Option<(f64, Instant)>,
}

fn same_fingers(a: &Points, b: &Points) -> bool {
    a.keys().eq(b.keys())
}

impl Playback {
    pub fn is_idle(&self) -> bool {
        self.ahead.is_empty() && self.shown.is_empty()
    }

    /// `t`: when the fingers were there, on the receiver's clock in ms.
    pub fn push(&mut self, points: Points, t: Option<f64>, now: Instant) {
        if self.is_idle() {
            self.clock = None;
            self.from = None;
        }
        let mut at = now;
        if let Some(t) = t {
            // The quickest message so far sets the clocks.
            let (t0, begin) = *self.clock.get_or_insert((t, now));
            let since = Duration::try_from_secs_f64((t - t0) / 1e3).unwrap_or_default();
            at = begin + since;
            if at > now || now - at > DELAY {
                self.clock = Some((t, now));
                at = now;
            }
        }
        let last = self.ahead.back().or(self.from.as_ref());
        if let Some((before, old)) = last {
            at = at.max(*before);
            if at - *before > REST && same_fingers(old, &points) {
                let rested = (at - STEP, old.clone());
                self.ahead.push_back(rested);
            }
        }
        self.ahead.push_back((at, points));
    }

    /// What to show now: usually one position, more when fingers landed or
    /// lifted since. Empty when nothing changed.
    pub fn next(&mut self, now: Instant) -> Vec<Points> {
        let mut out = Vec::new();
        while self.ahead.front().is_some_and(|(at, _)| *at + DELAY <= now) {
            let (at, points) = self.ahead.pop_front().expect("checked");
            if !same_fingers(&points, &self.shown) {
                // Where the fingers got to before one landed or lifted.
                if let Some((_, last)) = &self.from
                    && *last != self.shown
                    && same_fingers(last, &self.shown)
                {
                    out.push(last.clone());
                }
                self.shown = points.clone();
                out.push(points.clone());
            }
            self.from = Some((at, points));
        }
        let Some((from, a)) = &self.from else {
            return out;
        };
        let mut show = a.clone();
        if let Some((to, b)) = self.ahead.front()
            && same_fingers(a, b)
        {
            let part = (now - DELAY).saturating_duration_since(*from).as_secs_f64();
            let part = (part / (*to - *from).as_secs_f64().max(1e-6)).min(1.0);
            for (p, q) in show.values_mut().zip(b.values()) {
                *p = (p.0 + (q.0 - p.0) * part, p.1 + (q.1 - p.1) * part);
            }
        }
        if show != self.shown {
            self.shown = show.clone();
            out.push(show);
        }
        out
    }

    /// Forget everything: the gesture was called off.
    pub fn clear(&mut self) {
        *self = Self::default();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ms(v: f64) -> Duration {
        Duration::from_secs_f64(v / 1e3)
    }

    fn one(x: f64) -> Points {
        [(1, (x, 0.0))].into()
    }

    /// A finger that moves 1 a ms, sent at `sent` ms (with its time or not)
    /// and shown at 60 Hz: the steps from frame to frame.
    fn steps(sent: &[(f64, f64)], stamped: bool) -> Vec<f64> {
        let start = Instant::now();
        let mut p = Playback::default();
        let (mut i, mut shown) = (0, Vec::new());
        for frame in 0..30 {
            let now = f64::from(frame) * 16.67 + 5.0;
            while i < sent.len() && sent[i].1 <= now {
                let (t, arrives) = sent[i];
                p.push(one(t), stamped.then_some(t + 9e6), start + ms(arrives));
                i += 1;
            }
            shown.extend(p.next(start + ms(now)).last().map(|p| p[&1].0));
        }
        shown.windows(2).map(|w| w[1] - w[0]).collect()
    }

    #[test]
    fn every_frame_moves_as_far() {
        // 60 a second against 60 frames, at every offset between the two.
        for offset in 0..16 {
            let sent: Vec<_> = (0..40)
                .map(|i| f64::from(i) * 16.7 + f64::from(offset))
                .map(|t| (t, t))
                .collect();
            for step in &steps(&sent, false)[2..26] {
                assert!((step - 16.67).abs() < 0.2, "{offset}: {step}");
            }
        }
    }

    #[test]
    fn pairs_that_arrive_together_are_spaced_by_their_time() {
        let sent: Vec<_> = (0..80)
            .map(|i| (f64::from(i) * 8.35, f64::from(i / 2 * 2 + 1) * 8.35))
            .collect();
        for step in &steps(&sent, true)[3..26] {
            assert!((step - 16.67).abs() < 0.2, "{step}");
        }
    }

    #[test]
    fn a_rest_does_not_become_a_slow_move() {
        let start = Instant::now();
        let mut p = Playback::default();
        p.push(one(0.0), None, start);
        assert_eq!(p.next(start + DELAY), [one(0.0)]);
        p.push(one(10.0), None, start + ms(500.0));
        assert_eq!(p.next(start + ms(500.0)), Vec::<Points>::new());
        assert_eq!(p.next(start + ms(518.0)), [one(10.0)]);
    }

    #[test]
    fn landing_and_lifting_keep_their_order() {
        let start = Instant::now();
        let mut p = Playback::default();
        let two: Points = [(1, (5.0, 0.0)), (2, (9.0, 0.0))].into();
        p.push(one(0.0), None, start);
        p.push(two.clone(), None, start + ms(4.0));
        p.push(one(6.0), None, start + ms(8.0));
        p.push(Points::new(), None, start + ms(12.0));
        let all = p.next(start + ms(100.0));
        assert_eq!(all, [one(0.0), two, one(6.0), Points::new()]);
        assert!(p.is_idle());
    }

    #[test]
    fn a_lift_is_where_the_finger_got_to() {
        let start = Instant::now();
        let mut p = Playback::default();
        p.push(one(0.0), None, start);
        p.next(start + DELAY);
        p.push(one(7.0), None, start + ms(16.0));
        p.push(Points::new(), None, start + ms(17.0));
        assert_eq!(p.next(start + ms(60.0)), [one(7.0), Points::new()]);
    }
}
