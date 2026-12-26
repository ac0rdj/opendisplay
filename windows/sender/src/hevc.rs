//! HEVC access units for the wire (PROTOCOL.md §5.1): what `annexb` does for
//! H.264. No Windows API, so it unit-tests anywhere.

use opendisplay_proto::video::{START_CODE, nal_units, normalize_start_codes};

use crate::annexb::Encoded;

const VPS: u8 = 32;
const SPS: u8 = 33;
const PPS: u8 = 34;
const AUD: u8 = 35;

fn kind(nal: &[u8]) -> u8 {
    nal.first().map_or(0xff, |b| b >> 1 & 0x3f)
}

fn is_parameter_set(nal: &[u8]) -> bool {
    matches!(kind(nal), VPS | SPS | PPS)
}

/// Slice types 0-31; 19 and 20 are IDR pictures.
fn is_picture(nal: &[u8]) -> bool {
    kind(nal) < 32
}

/// Puts VPS, SPS and PPS in front of every keyframe, the frame's own or the
/// last known ones, and takes repeats off other frames.
#[derive(Default)]
pub struct Assembler {
    /// VPS, SPS and PPS of the last keyframe, with start codes.
    sets: Vec<u8>,
}

impl Assembler {
    /// One encoder output as a wire access unit, or why it was dropped.
    /// `sequence_header`: the encoder's own parameter sets, asked only when
    /// a keyframe comes without them and none are known.
    pub fn push(
        &mut self,
        raw: &[u8],
        sequence_header: impl FnOnce() -> Vec<u8>,
    ) -> Result<Encoded, &'static str> {
        let annexb = normalize_start_codes(raw);
        let mut nals: Vec<&[u8]> = nal_units(&annexb).collect();
        if !nals.iter().any(|n| is_picture(n)) {
            return Err("carries no picture data");
        }
        let idr = nals.iter().any(|n| matches!(kind(n), 19 | 20));
        let own = parameter_sets(&nals);
        let mut out = Vec::with_capacity(annexb.len() + 128);
        if idr {
            if own.is_some() {
                self.sets = own.unwrap_or_default();
            } else if self.sets.is_empty() {
                let header = sequence_header();
                let units: Vec<&[u8]> = nal_units(&header).collect();
                self.sets = parameter_sets(&units).ok_or("a keyframe without VPS, SPS and PPS")?;
            }
            // The access unit delimiter, if any, comes first (H.265 7.4.2.4.4).
            let (delimiter, rest): (Vec<&[u8]>, _) = nals.into_iter().partition(|n| kind(n) == AUD);
            nals = rest;
            push_all(&mut out, &delimiter);
            out.extend_from_slice(&self.sets);
        } else if own.is_some_and(|sets| sets != self.sets) {
            return Err("a non-keyframe changes the parameter sets");
        }
        push_all(&mut out, nals.iter().filter(|n| !is_parameter_set(n)));
        Ok(Encoded { annexb: out, idr })
    }
}

/// VPS, SPS and PPS in that order, or `None` if one is missing.
fn parameter_sets(nals: &[&[u8]]) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    for want in [VPS, SPS, PPS] {
        push_all(&mut out, [nals.iter().find(|n| kind(n) == want)?]);
    }
    Some(out)
}

fn push_all<'a>(out: &mut Vec<u8>, nals: impl IntoIterator<Item = &'a &'a [u8]>) {
    for nal in nals {
        out.extend_from_slice(&START_CODE);
        out.extend_from_slice(nal);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn nal(kind: u8, body: u8) -> Vec<u8> {
        vec![kind << 1, 1, body, 0x80]
    }

    fn au(nals: &[Vec<u8>]) -> Vec<u8> {
        nals.iter()
            .flat_map(|n| [&START_CODE[..], n].concat())
            .collect()
    }

    #[test]
    fn keyframes_carry_their_parameter_sets() {
        let sets = [nal(VPS, 1), nal(SPS, 2), nal(PPS, 3)];
        let mut a = Assembler::default();
        let bare = au(&[nal(19, 9)]);
        assert!(a.push(&bare, Vec::new).is_err(), "none known yet");
        let whole = au(&[&sets[..], &[nal(19, 9)]].concat());
        let first = a.push(&bare, || au(&sets)).unwrap();
        assert!(first.idr);
        assert_eq!(first.annexb, whole);
        assert_eq!(a.push(&whole, Vec::new).unwrap().annexb, whole);
        // Known from before, and the delimiter stays in front.
        let delimited = au(&[nal(AUD, 0), nal(20, 9)]);
        let want = au(&[&[nal(AUD, 0)], &sets[..], &[nal(20, 9)]].concat());
        assert_eq!(a.push(&delimited, Vec::new).unwrap().annexb, want);
    }

    #[test]
    fn other_frames_carry_none() {
        let sets = [nal(VPS, 1), nal(SPS, 2), nal(PPS, 3)];
        let mut a = Assembler::default();
        a.push(&au(&[&sets[..], &[nal(19, 9)]].concat()), Vec::new)
            .unwrap();
        let repeated = au(&[&sets[..], &[nal(1, 9)]].concat());
        let p = a.push(&repeated, Vec::new).unwrap();
        assert!(!p.idr);
        assert_eq!(p.annexb, au(&[nal(1, 9)]));
        let changed = au(&[nal(VPS, 1), nal(SPS, 7), nal(PPS, 3), nal(1, 9)]);
        assert!(a.push(&changed, Vec::new).is_err());
        assert!(a.push(&au(&sets), Vec::new).is_err(), "no picture");
    }
}
