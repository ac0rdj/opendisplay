# od-selftest

Measures the Windows sender without an iPad. The receiver is this PC: loopback
TCP and the Windows receiver's decoder. The USB cable, the iPad's decoder and
its screen are not in any figure.

```
cargo run --release -p od-windows-selftest -- encoder   # codecs and bitrates: ms, Mbit/s, PSNR, rate after a rest
cargo run --release -p od-windows-selftest -- stream    # a stroke on a drawn picture to the decoded one, tiles on and off in turn
cargo run --release -p od-windows-selftest -- desktop   # the real sender on a real screen
cargo run --release -p od-windows-selftest -- play --pid <id> <file>   # gestures from a file into another app
```

`encoder` and `stream` show nothing and run on a locked PC.

`desktop` covers a screen with an ink window, moves the pointer and takes about
two minutes. It needs an unlocked PC, waits for a minute without mouse or
keyboard, and stops when somebody touches either. It checks pressure, tilt,
roll, the eraser, two fingers that pan, zoom and turn at once, contacts that
hold still, and the bitrate of a pan after a rest. It measures a Pencil sample
to the app's event, and to its ink in the decoded picture. Over loopback the
sender uses its network tile budget, not the cable's.

`play` sends the pans, pinches, strokes and shortcuts a file lists (the steps are
in `src/play.rs`) through the sender to an app that is open. It waits for a quiet
minute as well, and sends nothing where another app's window is in the way.
