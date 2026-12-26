//! `od-selftest`: measures the sender without an iPad. See README.md.

#[cfg(windows)]
mod artwork;
#[cfg(windows)]
mod encoder;
#[cfg(windows)]
mod stats;

#[cfg(windows)]
#[derive(clap::Parser)]
enum Command {
    /// Encoders and tiles on a drawn picture. Shows nothing, needs no desktop.
    Encoder(encoder::Args),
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
    }
}

#[cfg(not(windows))]
fn main() {
    eprintln!("od-selftest runs on Windows only");
}
