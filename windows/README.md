# OpenDisplay on Windows

A Cargo workspace with one lock for the Windows apps:

- [`receiver/`](receiver/README.md): `od-receiver.exe`, shows a sender's desktop on a Windows PC.
- [`sender/`](sender/README.md): a Windows sender, imported from vhdlmike-labs/opendisplay-win.
- [`selftest/`](selftest/README.md): `od-selftest.exe`, measures the sender without an iPad.

Build and test everything from here with `cargo test --workspace`.
