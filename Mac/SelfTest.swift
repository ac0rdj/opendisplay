import AppKit
import AVFoundation
import Network

/// `OpenDisplay --selftest`: the whole trip without an iPad. The real sender
/// streams a virtual display to the real receiver code over loopback; a canvas
/// on that virtual display inks the strokes it gets, and the time from pen
/// sample to ink in the received picture is measured.
///
/// Nothing appears on the user's own screen, but the pointer is used for about
/// 15 seconds, so it waits until nobody has touched the Mac for a while.
/// Exit codes: 0 pass, 1 fail, 3 skipped because the Mac is in use.
@available(macOS 14.0, *)
@MainActor
final class SelfTest {
    private static let port: UInt16 = 19200
    private static let picture = CGSize(width: 2360, height: 1640)   // iPad Air 5
    var receiver: StreamReceiver!
    var sender: MacSender!
    private var canvas: TestCanvas?
    private var failures: [String] = []

    let lock = NSLock()
    nonisolated(unsafe) var remote = RemotePicture()
    nonisolated(unsafe) var ghost = GhostInk()
    nonisolated(unsafe) var delays: [Double] = []
    nonisolated(unsafe) var tileUpdates = 0
    nonisolated(unsafe) var frameAges: [Double] = []
    nonisolated(unsafe) var videoFrames = 0
    nonisolated(unsafe) var recording: FileHandle?
    nonisolated(unsafe) var ghostShown = 0, ghostAsked = 0

    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let test = SelfTest()
        Task { @MainActor in
            let code = await test.go()
            exit(code)
        }
        app.run()
        exit(1)
    }

    func say(_ s: String) { print(s); fflush(stdout) }
    func check(_ ok: Bool, _ what: String) {
        say("\(ok ? "ok  " : "FAIL") \(what)")
        if !ok { failures.append(what) }
    }

    private static var idleSeconds: Double {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }

    private func go() async -> Int32 {
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            say("SKIPPED: needs Screen Recording and Accessibility"); return 3
        }
        let deadline = Date().addingTimeInterval(600)
        while UserDefaults.standard.integer(forKey: "selftestPort") == 0, Self.idleSeconds < 15 {
            guard Date() < deadline else { say("SKIPPED: the Mac is in use"); return 3 }
            try? await Task.sleep(for: .seconds(2))
        }
        let home = CGEvent(source: nil)?.location ?? .zero
        defer {
            sender?.stop()
            CGWarpMouseCursorPosition(home)
        }
        // `-selftestPort 9000`: stream the canvas to a running receiver (the app
        // in a simulator) instead, to look at its side.
        let other = UInt16(clamping: UserDefaults.standard.integer(forKey: "selftestPort"))
        if other == 0 { startReceiver() }
        let port = NWEndpoint.Port(rawValue: other == 0 ? Self.port : other)!
        sender = MacSender(transport: .tcp(.hostPort(host: "127.0.0.1", port: port)),
                           name: "Self test", mode: .extend, displaySerial: 0x5E1F)
        sender.actsWired = !UserDefaults.standard.bool(forKey: "asNetwork")
        try? await sender.start()
        guard await wait(12, { self.sender.virtualDisplayID != 0 && (other != 0 || self.videoFrames > 0) }) else {
            check(false, "a picture arrives"); return 1
        }
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == sender.virtualDisplayID
        }) else { check(false, "virtual screen"); return 1 }
        say("display \(Int(screen.frame.width))x\(Int(screen.frame.height)) pt at \(screen.maximumFramesPerSecond) Hz")
        if let app = UserDefaults.standard.string(forKey: "selftestApp") {
            await drawInApp(app, on: screen)
            say(failures.isEmpty ? "PASS" : "FAIL: \(failures.count)")
            return failures.isEmpty ? 0 : 1
        }
        let canvas = TestCanvas(on: screen)
        self.canvas = canvas
        // Let the canvas appear and the picture settle and sharpen.
        try? await Task.sleep(for: .seconds(2))

        if other != 0 {
            // Zoom and turn go to the frontmost app only.
            let front = NSWorkspace.shared.frontmostApplication
            canvas.takeKeyboard()
            defer { front?.activate() }
            await canvas.showOff(seconds: 45) { self.say($0) }
            say("events from the receiver: \(canvas.samples) pen, \(canvas.foreign) other, pan \(canvas.pan), zoom \(canvas.zoom), turn \(canvas.turn)")
            if let tiles = sender.tileSummary { say(tiles) }
            canvas.close()
            return 0
        }

        await strokes()
        await navigation(canvas)
        await motion(canvas)
        await exactness()
        report(canvas)
        await abuse(canvas)
        say(failures.isEmpty ? "PASS" : "FAIL: \(failures.count)")
        canvas.close()
        return failures.isEmpty ? 0 : 1
    }

    func wait(_ seconds: Double, _ ready: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if ready() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ready()
    }

    private func startReceiver() {
        UserDefaults.standard.register(defaults: ["metalRenderer": true])
        let hz = max(60, UserDefaults.standard.integer(forKey: "selftestHz"))
        let r = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(), deviceKind: "iPad",
                               fallbackServiceName: "OpenDisplay self test",
                               hevcCapability: VideoCapability(codec: "hevc", maxWidth: 2360, maxHeight: 2360, maxFrameRate: hz))
        r.helloFeatures = [TileStream.helloFeature]
        r.offersPenLane = true
        r.setPanel(pixelsWide: Int(Self.picture.width), pixelsHigh: Int(Self.picture.height), scale: 2, displayMaxFrameRate: hz)
        r.onDecodedFrame = { [weak self] buffer, captureMs in
            if let captureMs { self?.lock.withLock { self?.frameAges.append(Date().timeIntervalSince1970 * 1000 - captureMs) } }
            self?.changed { $0.setVideoFrame(buffer) }
            self?.videoFrames += 1
        }
        r.onTiles = { [weak self] update in
            self?.record(update)
            self?.changed { $0.apply(update) }
            if !update.refinement { self?.tileUpdates += 1 }
        }
        r.start(port: Self.port)
        receiver = r
    }

    private nonisolated func changed(_ change: (inout RemotePicture) -> Void) {
        lock.lock(); defer { lock.unlock() }
        change(&remote)
        let now = CACurrentMediaTime()
        remote.read { read in ghost.pictureChanged(at: now, read: read) }
    }

    /// Loops drawn at 240 samples a second, as Apple Pencil does.
    private func strokes() async {
        tileUpdates = 0; videoFrames = 0
        for stroke in 0..<6 {
            let cx = 0.2 + Double(stroke % 3) * 0.3, cy = stroke < 3 ? 0.3 : 0.7
            let begin = CACurrentMediaTime()
            var i = 0
            while i <= 240 {
                let due = begin + Double(i) / 240
                let now = CACurrentMediaTime()
                if due > now { try? await Task.sleep(for: .seconds(due - now)) }
                let a = Double(i) / 240 * 4 * .pi, r = 0.04 + Double(i) / 240 * 0.08
                let x = cx + cos(a) * r, y = cy + sin(a) * r * 1.4
                let phase = i == 0 ? "down" : i == 240 ? "up" : "move"
                sample(phase, x: x, y: y)
                i += 1
            }
            try? await Task.sleep(for: .milliseconds(250))
            lock.withLock { delays += ghost.takeInkDelays() }
        }
    }

    func sample(_ phase: String, x: Double, y: Double, pressure: Double = 0.6, tool: PencilTool = .pen) {
        let now = CACurrentMediaTime()
        record(phase, x: x, y: y, pressure: pressure)
        lock.withLock {
            let p = CGPoint(x: x * (Self.picture.width - 1), y: y * (Self.picture.height - 1))
            remote.read { read in
                switch phase {
                case "down": ghost.begin(at: p, time: now, pressure: pressure, read: read)
                case "move": ghost.add(p, time: now, pressure: pressure, read: read)
                default: ghost.end()
                }
            }
            if phase == "move" {
                ghostAsked += 1
                if ghost.ink(at: now, tip: p) != nil { ghostShown += 1 }
            }
        }
        receiver.sendPencil(phase: phase, x: x, y: y, pressure: phase == "up" ? 0 : pressure, azimuth: 1, altitude: 0.9,
                            rotation: 0.5, tool: tool)
    }

    /// Pan, zoom and turn in one gesture, as two fingers do.
    private func navigation(_ canvas: TestCanvas) async {
        canvas.resetGestures()
        // Zoom and turn go to the frontmost app only.
        let front = NSWorkspace.shared.frontmostApplication
        canvas.takeKeyboard()
        defer { front?.activate() }
        try? await Task.sleep(for: .milliseconds(300))
        receiver.sendTouch(phase: "moved", x: 0.5, y: 0.5)
        receiver.sendScroll(dx: 0, dy: 0, phase: "began", time: CACurrentMediaTime())
        receiver.sendMagnify(phase: "began", magnification: 0, time: CACurrentMediaTime())
        receiver.sendRotate(phase: "began", rotation: 0, time: CACurrentMediaTime())
        for _ in 0..<60 {
            receiver.sendScroll(dx: 4, dy: 2, phase: "changed", time: CACurrentMediaTime())
            receiver.sendMagnify(phase: "changed", magnification: 0.01, time: CACurrentMediaTime())
            receiver.sendRotate(phase: "changed", rotation: 0.5, time: CACurrentMediaTime())
            try? await Task.sleep(for: .milliseconds(8))
        }
        receiver.sendScroll(dx: 0, dy: 0, phase: "ended", time: CACurrentMediaTime())
        receiver.sendMagnify(phase: "ended", magnification: 0, time: CACurrentMediaTime())
        receiver.sendRotate(phase: "ended", rotation: 0, time: CACurrentMediaTime())
        try? await Task.sleep(for: .milliseconds(400))
        check(abs(canvas.pan.x - 120) < 3 && abs(canvas.pan.y - 60) < 3,
              "pan arrives whole: \(Int(canvas.pan.x)),\(Int(canvas.pan.y)) of 120,60 pt")
        check(abs(canvas.zoom - pow(1.01, 60)) < 0.01, String(format: "zoom arrives whole: %.3f of %.3f", canvas.zoom, pow(1.01, 60)))
        check(abs(canvas.turn - 30) < 0.1, String(format: "turn arrives whole: %.1f of 30 degrees", canvas.turn))
        check(canvas.gesturesOverlapped, "pan, zoom and turn overlap")
    }

    /// The whole canvas moves, as in a pan, zoom or turn: all of it is video.
    private func motion(_ canvas: TestCanvas) async {
        lock.withLock { frameAges = [] }
        let bytes = sender.videoBytes
        let begin = CACurrentMediaTime()
        while case let t = CACurrentMediaTime() - begin, t < 3 {
            canvas.shift(to: CGPoint(x: 200 * sin(t * 4), y: 120 * sin(t * 3)))
            try? await Task.sleep(for: .milliseconds(8))
        }
        let ages = lock.withLock { frameAges }.sorted()
        let mbps = Double(sender.videoBytes - bytes) * 8 / 3e6
        canvas.shift(to: .zero)
        guard ages.count > 10 else { return check(false, "the canvas moves") }
        say(String(format: "whole canvas moving: %.0f frames/s, capture -> decoded p50 %.1f ms, p95 %.1f ms, max %.1f ms, %.0f Mbps",
                   Double(ages.count) / 3, ages[ages.count / 2], ages[ages.count * 95 / 100], ages.last!, mbps))
        check(ages.count > 150, "a moving canvas keeps its frame rate")
        check(mbps < 100, "motion after a rest stays near the set bitrate")
    }

    /// Once still, the received picture must equal the captured one.
    private func exactness() async {
        try? await Task.sleep(for: .seconds(2))
        guard MacSender.isOnByDefault("tileLane") else { return }
        guard let truth = sender.lastCapture else { return check(false, "a capture to compare with") }
        var expected = RemotePicture()
        expected.setVideoFrame(truth)
        let w = CVPixelBufferGetWidth(truth), h = CVPixelBufferGetHeight(truth)
        let wrong: Int? = lock.withLock {
            guard let size = remote.size, size.width == w, size.height == h else { return nil }
            return remote.read { got in expected.read { want in
                stride(from: 0, to: w * h, by: 5).filter { got($0 % w, $0 / w) != want($0 % w, $0 / w) }.count
            } } ?? nil
        }
        check(wrong == 0, "still picture is lossless (\(wrong.map(String.init) ?? "?") of \(w * h / 5) pixels differ)")
    }

    private func report(_ canvas: TestCanvas) {
        let ms = delays.map { $0 * 1000 }.sorted()
        func p(_ q: Double) -> String { ms.isEmpty ? "-" : String(format: "%.1f", ms[min(ms.count - 1, Int(Double(ms.count) * q))]) }
        check(ms.count > 60, "ink measured \(ms.count) times")
        check(canvas.samples == 6 * 241, "every pen sample reached the app (\(canvas.samples) of \(6 * 241))")
        if canvas.foreign > 0 { say("note: \(canvas.foreign) mouse events from somebody using the Mac") }
        check(canvas.pressures.allSatisfy { abs($0 - 0.6) < 0.01 }, "pressure arrives unchanged")
        check(canvas.sawTilt && canvas.sawRotation, "tilt and barrel roll arrive")
        say("pen sample -> ink in the received picture: p50 \(p(0.5)) ms, p90 \(p(0.9)) ms, p99 \(p(0.99)) ms")
        say("pen sample -> event in the app: p50 \(String(format: "%.2f", canvas.median(canvas.inputMs))) ms")
        say("picture updates while drawing: \(tileUpdates) tiles, \(videoFrames) video frames")
        say("instant ink ready for \(ghostAsked == 0 ? 0 : ghostShown * 100 / ghostAsked)% of moves")
        if let tiles = sender.tileSummary { say("last seconds, " + tiles) }
    }

    /// What a hurried hand does, and a cable that comes out mid-stroke.
    private func abuse(_ canvas: TestCanvas) async {
        func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
        canvas.resetPen()
        for i in 0..<40 {
            let x = 0.2 + Double(i % 8) * 0.07, y = 0.2 + Double(i / 8) * 0.1
            sample("down", x: x, y: y); await pause(4)
            sample("up", x: x, y: y); await pause(25)
        }
        await pause(300)
        check(canvas.downs == 40 && canvas.ups == 40, "40 quick dots: \(canvas.downs) down, \(canvas.ups) up")

        canvas.resetPen()
        for i in 0...200 {
            sample(i == 0 ? "down" : "move", x: 0.2 + Double(i) / 400, y: 0.5, pressure: Double(i) / 200); await pause(4)
        }
        sample("up", x: 0.7, y: 0.5)
        await pause(200)
        let got = canvas.pressures
        check(got.count == 201 && zip(got, 0...200).allSatisfy { abs($0 - Double($1) / 200) < 0.01 },
              "a pressure ramp arrives step by step (\(Set(got).count) levels of 201)")

        canvas.resetPen(); canvas.resetGestures()
        for i in 0...60 { sample(i == 0 ? "down" : "move", x: 0.3 + Double(i) / 200, y: 0.6); await pause(4) }
        sample("up", x: 0.6, y: 0.6)
        receiver.sendScroll(dx: 0, dy: 0, phase: "began", time: CACurrentMediaTime())
        for _ in 0..<60 { receiver.sendScroll(dx: 4, dy: 2, phase: "changed", time: CACurrentMediaTime()); await pause(4) }
        receiver.sendScroll(dx: 0, dy: 0, phase: "ended", time: CACurrentMediaTime())
        await pause(400)
        check(abs(canvas.pan.x - 120) < 3 && canvas.ups == 1, "a pan right after the pen lifts arrives whole (\(Int(canvas.pan.x)) of 120 pt)")

        canvas.resetPen()
        for i in 0...60 { sample(i == 0 ? "down" : "move", x: 0.3 + Double(i) / 200, y: 0.7); await pause(4) }
        var began = CACurrentMediaTime()
        receiver.stop()
        let released = await wait(5) { canvas.ups == 1 }
        check(released, String(format: "pulled mid-stroke: the pen is let go after %.0f ms", (CACurrentMediaTime() - began) * 1000))
        await pause(1000)
        let frames = videoFrames
        began = CACurrentMediaTime()
        receiver.start(port: Self.port)
        let back = await wait(15) { self.videoFrames > frames }
        check(back, String(format: "plugged back in: a picture after %.1f s", CACurrentMediaTime() - began))
    }
}

/// A borderless window over the virtual display: a page of text to draw on,
/// inked straight from the tablet events, as a simple drawing app would.
@available(macOS 14.0, *)
@MainActor
private final class TestCanvas {
    private let panel: NSPanel
    private let view: InkView
    var samples: Int { view.samples }
    var foreign: Int { view.foreign }
    var pressures: [Double] { view.pressures }
    var sawTilt: Bool { view.sawTilt }
    var sawRotation: Bool { view.sawRotation }
    var inputMs: [Double] { view.inputMs }
    var pan: CGPoint { view.pan }
    var zoom: Double { view.zoom }
    var turn: Double { view.turn }
    var gesturesOverlapped: Bool { view.order.contains("szr") || view.order.contains("zrs") || view.order.contains("rsz") }

    init(on screen: NSScreen) {
        panel = KeyPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        view = InkView(frame: CGRect(origin: .zero, size: screen.frame.size))
        panel.level = .screenSaver
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.contentView = view
        panel.setFrame(screen.frame, display: true)
        panel.orderFrontRegardless()
        NSEvent.isMouseCoalescingEnabled = false
    }

    func takeKeyboard() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() { panel.orderOut(nil) }
    func shift(to p: CGPoint) { view.offset = p; view.needsDisplay = true }

    /// Draws by itself, so a receiver has something moving to show.
    /// Reports gestures as they arrive.
    func showOff(seconds: Double, say: (String) -> Void) async {
        let start = CACurrentMediaTime()
        var last = ""
        while case let t = CACurrentMediaTime() - start, t < seconds {
            view.extend(to: CGPoint(x: 590 + cos(t * 3) * (100 + t * 6), y: 410 + sin(t * 3) * (100 + t * 6)))
            let now = String(format: "pan %.0f,%.0f zoom %.2f turn %.1f", pan.x, pan.y, zoom, turn)
            if now != last { say(String(format: "%.2fs ", t) + now + (NSApp.isActive ? "" : " (not frontmost)")); last = now }
            try? await Task.sleep(for: .milliseconds(8))
        }
    }
    var downs: Int { view.downs }
    var ups: Int { view.ups }
    func resetPen() { view.downs = 0; view.ups = 0; view.pressures = [] }
    func resetGestures() { view.pan = .zero; view.zoom = 1; view.turn = 0; view.order = "" }
    func median(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }

    /// Borderless windows refuse the keyboard, and with it gestures, unless told.
    private final class KeyPanel: NSPanel { override var canBecomeKey: Bool { true } }

    private final class InkView: NSView {
        var foreign = 0, downs = 0, ups = 0
        var samples = 0, pressures: [Double] = [], sawTilt = false, sawRotation = false
        var inputMs: [Double] = []
        var pan = CGPoint.zero, zoom = 1.0, turn = 0.0, order = ""
        private var strokes: [[CGPoint]] = []
        var offset = CGPoint.zero

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        private func note(_ event: NSEvent) {
            // A real mouse or trackpad, not the pen: somebody is at the Mac.
            guard event.subtype == .tabletPoint else { foreign += 1; return }
            samples += 1
            inputMs.append((ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000)
            if event.type != .leftMouseUp { pressures.append(Double(event.pressure)) }
            sawTilt = sawTilt || (event.subtype == .tabletPoint && event.tilt != .zero)
            sawRotation = sawRotation || (event.subtype == .tabletPoint && event.rotation != 0)
        }

        override func mouseDown(with event: NSEvent) {
            note(event); downs += 1
            strokes.append([convert(event.locationInWindow, from: nil)])
        }

        override func mouseDragged(with event: NSEvent) {
            note(event)
            extend(to: convert(event.locationInWindow, from: nil))
        }

        func extend(to p: CGPoint) {
            if strokes.isEmpty { strokes.append([p]) }
            guard let from = strokes.last?.last else { return }
            strokes[strokes.count - 1].append(p)
            setNeedsDisplay(CGRect(x: min(from.x, p.x), y: min(from.y, p.y),
                                   width: abs(from.x - p.x), height: abs(from.y - p.y)).insetBy(dx: -6, dy: -6))
        }

        override func mouseUp(with event: NSEvent) { note(event); ups += 1 }

        override func scrollWheel(with event: NSEvent) {
            pan.x += event.scrollingDeltaX; pan.y += event.scrollingDeltaY
            order += "s"
        }
        override func magnify(with event: NSEvent) { zoom *= 1 + event.magnification; order += "z" }
        override func rotate(with event: NSEvent) { turn += Double(event.rotation); order += "r" }

        override func draw(_ dirty: NSRect) {
            NSColor(white: 0.96, alpha: 1).setFill()
            dirty.fill()
            if offset != .zero { NSGraphicsContext.current?.cgContext.translateBy(x: offset.x, y: offset.y) }
            let text = "The quick brown fox jumps over the lazy dog 0123456789 " as NSString
            let font: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.lightGray]
            for row in Int(dirty.minY / 40)...Int(dirty.maxY / 40) {
                for column in 0..<4 { text.draw(at: CGPoint(x: 10 + column * 300, y: row * 40), withAttributes: font) }
            }
            NSColor(srgbRed: 0.75, green: 0.1, blue: 0.15, alpha: 1).setStroke()
            for stroke in strokes {
                let path = NSBezierPath()
                path.lineWidth = 5; path.lineCapStyle = .round; path.lineJoinStyle = .round
                // Only what touches the dirty area, so a long drawing stays quick.
                var open = false
                for (a, b) in zip(stroke, stroke.dropFirst()) {
                    guard dirty.insetBy(dx: -6, dy: -6).contains(a) || dirty.insetBy(dx: -6, dy: -6).contains(b) else { open = false; continue }
                    if !open { path.move(to: a); open = true }
                    path.line(to: b)
                }
                if !path.isEmpty { path.stroke() }
            }
        }
    }
}
