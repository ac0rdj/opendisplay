//! The receiving end: what an iPad does with the stream, on this PC. It keeps
//! the picture it shows as packed NV12 and notes when watched spots turn dark.

use std::io::{Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use od_windows_receiver::mf;
use opendisplay_proto::control::{Hello, VideoCap};
use opendisplay_proto::tiles;
use opendisplay_proto::{Channel, ControlMessage, Deframer, VideoFrame, classify, encode_frame};
use opendisplay_session::Now;
use opendisplay_session::receiver::{
    ReceiverAction, ReceiverConfig, ReceiverEvent, ReceiverSession,
};

/// Luma below this is ink; the test pages are all lighter.
const INK: u8 = 70;
const TOKEN: &str = "self-test";

/// What the receiver shows, and how it got there.
#[derive(Default)]
pub struct Shown {
    pub picture: Vec<u8>,
    pub size: (usize, usize),
    pub video_frames: u32,
    pub tile_updates: u32,
    pub refinements: u32,
    /// Payload bytes of video and tiles.
    pub bytes: u64,
    /// Capture to decoded picture, in ms; both clocks are this PC's.
    pub ages: Vec<f64>,
    /// When the picture changed.
    pub changes: Vec<Instant>,
    watched: Vec<(usize, usize, usize)>,
    /// Watched spots that turned dark, and when.
    pub inked: Vec<(usize, Instant)>,
    pub pen_lane: bool,
    pub problem: Option<String>,
    /// `strip` messages, as they came.
    pub strips: Vec<String>,
}

impl Shown {
    pub fn luma(&self, x: usize, y: usize) -> Option<u8> {
        self.picture.get(y * self.size.0 + x).copied()
    }

    /// Note when the spot turns dark. False if it is dark already.
    pub fn watch(&mut self, id: usize, x: usize, y: usize) -> bool {
        if self.luma(x, y).is_none_or(|l| l < INK) {
            return false;
        }
        self.watched.push((id, x, y));
        true
    }

    /// Forget what was measured, not the picture.
    pub fn restart(&mut self) {
        let old = std::mem::take(self);
        self.picture = old.picture;
        self.size = old.size;
        self.pen_lane = old.pen_lane;
        self.problem = old.problem;
        self.strips = old.strips;
    }

    /// The picture changed at `at`.
    fn changed(&mut self, at: Instant, captured: Option<f64>) {
        if let Some(captured) = captured {
            self.changes.push(at);
            self.ages
                .push(wall_ms() - at.elapsed().as_secs_f64() * 1e3 - captured);
        }
        let watched = std::mem::take(&mut self.watched);
        for (id, x, y) in watched {
            if self.luma(x, y).is_some_and(|l| l < INK) {
                self.inked.push((id, at));
            } else {
                self.watched.push((id, x, y));
            }
        }
    }
}

pub fn wall_ms() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
        * 1e3
}

pub struct Remote {
    pub addr: SocketAddr,
    shown: Arc<Mutex<Shown>>,
    main: Arc<Mutex<Option<TcpStream>>>,
    pen: Arc<Mutex<Option<TcpStream>>>,
}

impl Remote {
    /// Wait for a sender on the loopback interface, as a panel of `size`
    /// that decodes HEVC, with or without tiles.
    pub fn listen(size: (u32, u32), tiles: bool) -> Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0")?;
        let pen_listener = TcpListener::bind("127.0.0.1:0")?;
        let cap = |codec: &str| VideoCap {
            codec: codec.into(),
            max_frame_rate: Some(60),
            max_width: None,
            max_height: None,
            max_pixels_per_second: None,
        };
        let hello = Hello {
            pixels_wide: size.0,
            pixels_high: size.1,
            scale: 1.0,
            device: Some("self-test".into()),
            id: Some("self-test".into()),
            pv: Some(3),
            video_caps: Some(vec![cap("h264"), cap("hevc")]),
            features: tiles.then(|| vec![tiles::FEATURE.into()]),
            pen_port: Some(pen_listener.local_addr()?.port().into()),
            pen_token: Some(TOKEN.into()),
            ..Default::default()
        };
        let remote = Self {
            addr: listener.local_addr()?,
            shown: Arc::default(),
            main: Arc::default(),
            pen: Arc::default(),
        };
        let (shown, main) = (remote.shown.clone(), remote.main.clone());
        std::thread::spawn(move || {
            if let Err(e) = serve(&listener, hello, &shown, &main) {
                shown.lock().unwrap().problem.get_or_insert(e.to_string());
            }
        });
        let (shown, pen) = (remote.shown.clone(), remote.pen.clone());
        std::thread::spawn(move || {
            // The sender says who it is, then only listens.
            if let Ok((stream, _)) = pen_listener.accept() {
                let _ = stream.set_nodelay(true);
                *pen.lock().unwrap() = Some(stream);
                shown.lock().unwrap().pen_lane = true;
            }
        });
        Ok(remote)
    }

    pub fn shown(&self) -> MutexGuard<'_, Shown> {
        self.shown.lock().unwrap()
    }

    /// Pencil samples take the pen lane once it is there.
    pub fn send(&self, message: &ControlMessage) -> Result<()> {
        let frame = encode_frame(&message.to_payload()?);
        let pencil = matches!(
            message,
            ControlMessage::Pencil(_) | ControlMessage::Proximity(_)
        );
        if pencil && let Some(lane) = self.pen.lock().unwrap().as_mut() {
            return Ok(lane.write_all(&frame)?);
        }
        self.send_frame(&frame)
    }

    /// Fingers down now: `(id, x, y)`, normalized.
    pub fn send_touches(&self, phase: &str, points: &[(u32, f64, f64)]) -> Result<()> {
        let points: Vec<_> = points
            .iter()
            .map(|(id, x, y)| serde_json::json!({"id": id, "x": x, "y": y}))
            .collect();
        let message = serde_json::json!({"type": "touches", "phase": phase, "points": points});
        self.send_frame(&encode_frame(message.to_string().as_bytes()))
    }

    /// A `touches` message as an iPad sent it.
    pub fn send_raw(&self, message: &serde_json::Value) -> Result<()> {
        self.send_frame(&encode_frame(message.to_string().as_bytes()))
    }

    pub fn send_action(&self, action: &str, phase: &str) -> Result<()> {
        let message = serde_json::json!({"type": "action", "action": action, "phase": phase});
        self.send_frame(&encode_frame(message.to_string().as_bytes()))
    }

    fn send_frame(&self, frame: &[u8]) -> Result<()> {
        let mut main = self.main.lock().unwrap();
        Ok(main.as_mut().context("no sender")?.write_all(frame)?)
    }

    /// Wait up to `seconds` for `ready`.
    pub fn wait(&self, seconds: f64, ready: impl Fn(&Shown) -> bool) -> Result<bool> {
        let until = Instant::now() + Duration::from_secs_f64(seconds);
        loop {
            {
                let shown = self.shown();
                if let Some(problem) = &shown.problem {
                    anyhow::bail!("receiver: {problem}");
                }
                if ready(&shown) {
                    return Ok(true);
                }
            }
            if Instant::now() > until {
                return Ok(false);
            }
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}

impl Drop for Remote {
    fn drop(&mut self) {
        for stream in [&self.main, &self.pen] {
            if let Some(s) = stream.lock().unwrap().take() {
                let _ = s.shutdown(Shutdown::Both);
            }
        }
    }
}

fn serve(
    listener: &TcpListener,
    hello: Hello,
    shown: &Mutex<Shown>,
    main: &Mutex<Option<TcpStream>>,
) -> Result<()> {
    let runtime = mf::Runtime::start()?;
    let gpu = mf::Gpu::new(&runtime, None)?;
    let (mut stream, _) = listener.accept()?;
    stream.set_nodelay(true)?;
    stream.set_read_timeout(Some(Duration::from_millis(100)))?;
    *main.lock().unwrap() = Some(stream.try_clone()?);
    let begin = Instant::now();
    let now = || Now::new(begin.elapsed(), wall_ms());
    let mut session = ReceiverSession::new(ReceiverConfig::new(hello));
    let mut deframer = Deframer::for_receiver();
    let mut decoder: Option<mf::Decoder> = None;
    let mut size = (0u32, 0u32);
    let mut actions = session.handle(now(), ReceiverEvent::Connected);
    let mut buf = vec![0u8; 1 << 20];
    loop {
        for action in actions.drain(..) {
            match action {
                ReceiverAction::Send(frame) => {
                    if let Some(s) = main.lock().unwrap().as_mut() {
                        s.write_all(&frame)?;
                    }
                }
                ReceiverAction::StreamConfig(c) => {
                    size = (c.width, c.height);
                    decoder = Some(if c.codec == "hevc" {
                        mf::Decoder::hevc(&gpu, size)?
                    } else {
                        mf::Decoder::new(&gpu, false)?
                    });
                }
                ReceiverAction::Close(why) => anyhow::bail!("closed: {why:?}"),
                _ => {}
            }
        }
        match stream.read(&mut buf) {
            Ok(0) => return Ok(()),
            Ok(n) => deframer.push(&buf[..n]),
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) => {}
            // This end hung up.
            Err(_) => return Ok(()),
        }
        while let Some(payload) = deframer.next_frame()? {
            if tiles::is_tile_message(&payload) {
                let update = tiles::decode(&payload).context("a malformed tile message")?;
                let mut s = shown.lock().unwrap();
                anyhow::ensure!(update.apply(&mut s.picture), "tiles of another size");
                let at = Instant::now();
                s.bytes += payload.len() as u64;
                if update.refinement {
                    s.refinements += 1;
                } else {
                    s.tile_updates += 1;
                }
                s.changed(at, update.capture_ms.filter(|_| !update.refinement));
            } else if classify(&payload) == Channel::Video {
                let frame = VideoFrame::parse(&payload)?;
                let decoder = decoder.as_mut().context("video before streamConfig")?;
                let Some(picture) = decoder.decode(frame.annexb)? else {
                    continue;
                };
                gpu.finish()?;
                let at = Instant::now();
                // Reading it back is the test's own work, not latency.
                let nv12 = picture.read_nv12(&gpu)?;
                let mut s = shown.lock().unwrap();
                s.picture = nv12;
                s.size = (size.0 as usize, size.1 as usize);
                s.bytes += payload.len() as u64;
                s.video_frames += 1;
                s.changed(at, frame.telemetry.cap);
            } else {
                if let Ok(v) = serde_json::from_slice::<serde_json::Value>(&payload)
                    && v["type"] == "strip"
                {
                    shown.lock().unwrap().strips.push(v.to_string());
                }
                let frame = encode_frame(&payload);
                actions.append(&mut session.handle(now(), ReceiverEvent::Bytes(&frame)));
            }
        }
        actions.append(&mut session.handle(now(), ReceiverEvent::Tick));
    }
}
