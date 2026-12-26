//! The pen's own connection (PROTOCOL.md §6.12): Pencil samples arrive on it
//! without waiting behind other traffic.

use std::io::{Read, Write};
use std::net::{IpAddr, Shutdown, TcpStream};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Result, bail};
use opendisplay_proto::control::Hello;
use opendisplay_proto::{ControlMessage, Deframer, encode_frame};
use opendisplay_session::sender::SenderAction;
use tracing::{debug, info};

use super::Event;
use crate::usbmux;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(2);

/// The lane one `hello` offered. Closes when dropped.
pub(super) struct PenLane {
    offer: (u16, String),
    link: Arc<Mutex<Link>>,
}

/// Dialled on the lane's own thread, which may take a while.
#[derive(Default)]
struct Link {
    stream: Option<TcpStream>,
    closed: bool,
}

/// What a `hello` offers, if it does.
fn offer(hello: &Hello) -> Option<(u16, String)> {
    let port = u16::try_from(hello.pen_port?).ok().filter(|&p| p > 0)?;
    let token = hello.pen_token.clone().filter(|t| !t.is_empty())?;
    Some((port, token))
}

impl PenLane {
    /// Keep `lane` in step with `hello`. Without a lane the receiver sends
    /// the pen on the main connection, so a failure costs nothing but speed.
    pub fn update(
        lane: &mut Option<Self>,
        hello: &Hello,
        peer: Option<IpAddr>,
        cable: Option<&str>,
        events: &Sender<Event>,
    ) {
        let wanted = offer(hello);
        if lane.as_ref().map(|l| &l.offer) == wanted.as_ref() {
            return;
        }
        *lane = wanted.map(|offer| {
            let link = Arc::new(Mutex::new(Link::default()));
            let (shared, to) = (link.clone(), offer.clone());
            let (cable, events) = (cable.map(str::to_owned), events.clone());
            std::thread::spawn(move || match open(&to, peer, cable.as_deref(), &shared) {
                Ok(mut stream) => {
                    info!("the pen has its own connection (port {})", to.0);
                    let why = read(&mut stream, &events);
                    debug!("pen lane closed: {why:?}");
                }
                Err(e) => info!("no lane for the pen, it shares the connection: {e:#}"),
            });
            Self { offer, link }
        });
    }
}

impl Drop for PenLane {
    fn drop(&mut self) {
        let mut link = self.link.lock().unwrap_or_else(|e| e.into_inner());
        link.closed = true;
        if let Some(s) = &link.stream {
            let _ = s.shutdown(Shutdown::Both);
        }
    }
}

fn open(
    (port, token): &(u16, String),
    peer: Option<IpAddr>,
    cable: Option<&str>,
    link: &Mutex<Link>,
) -> Result<TcpStream> {
    let mut stream = match (cable, peer) {
        (Some(cable), _) => {
            let Some(udid) = cable.strip_prefix("usb:") else {
                bail!("not offered over adb");
            };
            usbmux::connect_serial(udid, *port)?
        }
        (None, Some(ip)) => TcpStream::connect_timeout(&(ip, *port).into(), CONNECT_TIMEOUT)?,
        (None, None) => bail!("no address"),
    };
    stream.set_nodelay(true)?;
    let hello = serde_json::json!({"type": "penHello", "token": token}).to_string();
    stream.write_all(&encode_frame(hello.as_bytes()))?;
    let mut link = link.lock().unwrap_or_else(|e| e.into_inner());
    if link.closed {
        bail!("no longer wanted");
    }
    link.stream = Some(stream.try_clone()?);
    Ok(stream)
}

fn read(stream: &mut TcpStream, events: &Sender<Event>) -> Result<()> {
    let mut deframer = Deframer::for_sender();
    let mut buf = vec![0u8; 16 << 10];
    loop {
        let n = stream.read(&mut buf)?;
        if n == 0 {
            return Ok(());
        }
        deframer.push(&buf[..n]);
        while let Some(payload) = deframer.next_frame()? {
            // Nothing but the pen: the session's state is not touched here.
            let action = match ControlMessage::parse(&payload) {
                Ok(ControlMessage::Pencil(p)) => SenderAction::Pencil(p),
                Ok(ControlMessage::Proximity(p)) => SenderAction::Proximity(p),
                _ => continue,
            };
            events.send(Event::Pen(action))?;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::sync::mpsc;

    fn hello(port: u16, token: &str) -> Hello {
        Hello {
            pen_port: Some(port.into()),
            pen_token: Some(token.into()),
            ..Default::default()
        }
    }

    #[test]
    fn says_who_it_is_and_passes_only_the_pen_on() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let (tx, rx) = mpsc::channel();
        let local = Some(IpAddr::from([127, 0, 0, 1]));
        let mut lane = None;
        PenLane::update(&mut lane, &hello(port, "secret"), local, None, &tx);
        let (mut s, _) = listener.accept().unwrap();
        let mut frames = Deframer::for_sender();
        let mut buf = [0; 256];
        let first = loop {
            let n = s.read(&mut buf).unwrap();
            frames.push(&buf[..n]);
            if let Some(f) = frames.next_frame().unwrap() {
                break serde_json::from_slice::<serde_json::Value>(&f).unwrap();
            }
        };
        let want = serde_json::json!({"type": "penHello", "token": "secret"});
        assert_eq!(first, want);

        s.write_all(&encode_frame(br#"{"type":"closing"}"#))
            .unwrap();
        let pen = br#"{"type":"pencil","phase":"down","x":0.5,"y":0.25,"pressure":1,"azimuth":0,"altitude":1}"#;
        s.write_all(&encode_frame(pen)).unwrap();
        let Event::Pen(SenderAction::Pencil(p)) = rx.recv().unwrap() else {
            panic!("not a pen sample");
        };
        assert_eq!((p.x, p.y), (0.5, 0.25));

        // The same offer again keeps it; one without a port closes it.
        PenLane::update(&mut lane, &hello(port, "secret"), local, None, &tx);
        assert!(lane.is_some());
        PenLane::update(&mut lane, &Hello::default(), local, None, &tx);
        assert!(lane.is_none());
        assert_eq!(s.read(&mut buf).unwrap(), 0);
    }

    #[test]
    fn half_an_offer_is_none() {
        assert_eq!(offer(&hello(9003, "")), None);
        assert_eq!(offer(&hello(0, "secret")), None);
        assert_eq!(offer(&Hello::default()), None);
    }
}
