# An iPad on the cable, step by step

What a PC needs once before the iPad can be a pen display over USB.
`od-sender doctor` shows what is still missing.

1. **Apple's USB service.** Install **Apple Devices** from the Microsoft Store
   if it is missing, and open it once. It starts the service that listens on
   `127.0.0.1:27015`; it also starts at sign-in.
2. **Trust.** Plug the iPad in, unlock it, tap **Trust** and enter its passcode.
3. **The virtual screen.** The driver files come with the release zip. For a
   build of your own, take `VirtualDisplayDriver-x86.Driver.Only.zip` from the
   [25.7.23 release](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23),
   compare its SHA-256 with the one in `.github/workflows/windows-release.yml`,
   and put `MttVDD.inf`, `MttVDD.dll` and `mttvdd.cat` in a `driver` folder next
   to `od-sender.exe`. Then run `od-sender install-driver` and accept the
   administrator prompt. No test signing and no restart is asked for.
   `od-sender uninstall-driver` takes it out again.
4. **Connect.** Open OpenDisplay on the iPad and run `od-sender run`.

The screen's modes include the iPad Air's 2360x1640.

## Clip Studio Paint

Set its tablet service to **Tablet PC**: File > Preferences > Tablet. With
Wintab it does not read the pen, so every line has full width and the eraser
draws. The change works at once, without a restart.

Tried with 1.11.6 on Tablet PC: line width follows pressure and the eraser
erases. Tried on Wintab: two fingers pan, zoom and turn the canvas, and undo and
redo work. One finger draws there.

A gesture can pan, zoom and turn at once and change halfway. Measured with
replayed fingers and a small canvas on a 60 Hz monitor: a pan draws 60 new
pictures a second, a turn about 50, a zoom about 30, with the app's main
thread mostly waiting. That is the app: OpenDisplay sent every picture that
changed. Near 66.7 % and 100 % the zoom sticks.
