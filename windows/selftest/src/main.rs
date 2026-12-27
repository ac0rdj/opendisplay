//! `od-selftest`: measures the sender without an iPad. See README.md.

#[cfg(windows)]
mod artwork;
#[cfg(windows)]
mod canvas;
#[cfg(windows)]
mod desktop;
#[cfg(windows)]
mod encoder;
#[cfg(windows)]
mod play;
#[cfg(windows)]
mod remote;
#[cfg(windows)]
mod stage;
#[cfg(windows)]
mod stats;
#[cfg(windows)]
mod stream;

#[cfg(windows)]
#[derive(clap::Parser)]
enum Command {
    /// Encoders and tiles on a drawn picture. Shows nothing, needs no desktop.
    Encoder(encoder::Args),
    /// Strokes from a drawn picture to the decoded one, with and without
    /// tiles. Shows nothing, needs no desktop.
    Stream(stream::Args),
    /// The real sender on a real screen: pen, fingers and latency. Covers
    /// the screen for about two minutes and moves the pointer.
    Desktop(desktop::Args),
    /// Gestures from a file into whatever app is on a screen.
    Play(play::Args),
}

#[cfg(windows)]
fn main() -> anyhow::Result<()> {
    use clap::Parser;
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "warn".into()),
        )
        .with_writer(std::io::stderr)
        .init();
    match Command::parse() {
        Command::Encoder(args) => encoder::run(&args),
        Command::Stream(args) => stream::run(&args),
        Command::Desktop(args) => desktop::run(&args),
        Command::Play(args) => play::run(&args),
    }
}

#[cfg(not(windows))]
fn main() {
    eprintln!("od-selftest runs on Windows only");
}
