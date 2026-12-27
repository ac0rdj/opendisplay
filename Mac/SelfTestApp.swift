import AppKit

/// `--selftest -selftestApp <bundle id>`: draw in a real drawing app instead of
/// the test canvas. The app must be running with an empty canvas open and a
/// brush chosen: this draws on it. Its window moves to the virtual display and
/// back. `-selftestShots <folder>` saves what the iPad would show.
@available(macOS 14.0, *)
extension SelfTest {
    func drawInApp(_ bundleID: String, on screen: NSScreen) async {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
              let window = mainWindow(of: app) else { return check(false, "\(bundleID) has a window") }
        let home = frame(of: window)
        let there = CGDisplayBounds(sender.virtualDisplayID)
        let front = NSWorkspace.shared.frontmostApplication
        setFrame(CGRect(origin: there.origin, size: there.size), of: window)
        app.activate()
        defer { setFrame(home, of: window); front?.activate() }
        try? await Task.sleep(for: .seconds(3))
        // `-selftestPort` too: the app on a simulated iPad, for somebody to touch.
        if receiver == nil {
            say("ready: 60 s of touches from the receiver")
            try? await Task.sleep(for: .seconds(60))
            return
        }
        shot("1-start")

        func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
        if UserDefaults.standard.bool(forKey: "selftestSculpt") { return await sculpt() }
        _ = lock.withLock { ghost.takeInkDelays() }
        ghostShown = 0; ghostAsked = 0; tileUpdates = 0; videoFrames = 0
        startRecording()
        // Lines with a swell in pressure, loops, a scribble, a slow curve, flicks.
        for row in 0..<2 {
            await line { t in (0.40 + t * 0.28, 0.27 + Double(row) * 0.04, sin(t * .pi)) }
            await inkArrived()
        }
        shot("2-pressure")
        for loop in 0..<3 {
            await line { t in (0.44 + Double(loop) * 0.09 + cos(t * 12) * 0.03, 0.40 + sin(t * 12) * 0.05, 0.6) }
            await inkArrived()
        }
        await line { t in (0.42 + t * 0.24, 0.54 + sin(t * 40) * 0.05, 0.7) }
        await inkArrived()
        await line { t in (0.42 + t * 0.08, 0.66 + sin(t * 5) * 0.02, 0.5) }
        await inkArrived()
        for flick in 0..<3 {
            await line(seconds: 0.12) { t in (0.54 + Double(flick) * 0.05 + t * 0.04, 0.70 - t * 0.06, 1 - t * 0.9) }
            await inkArrived()
        }
        try? recording?.close(); recording = nil
        shot("3-strokes")
        let ms = delays.map { $0 * 1000 }.sorted()
        if ms.count > 20 {
            say(String(format: "pen sample -> the app's own ink in the received picture: p50 %.1f ms, p90 %.1f ms, max %.1f ms (%d)",
                       ms[ms.count / 2], ms[ms.count * 9 / 10], ms.last!, ms.count))
        }
        check(ms.count > 20, "the app inks what the pen draws (\(ms.count) measured)")
        say("instant ink ready for \(ghostShown * 100 / max(1, ghostAsked))% of moves; \(tileUpdates) tiles, \(videoFrames) video frames")

        await line(tool: .eraser) { t in (0.40 + t * 0.28, 0.40, 0.8) }
        await pause(400)
        shot("4-eraser")

        lock.withLock { frameAges = [] }
        receiver.sendTouch(phase: "moved", x: 0.54, y: 0.5)
        await gesture(steps: 60) { receiver.sendScroll(dx: $0 == .changed ? 1.5 : 0, dy: $0 == .changed ? 1 : 0, phase: $0.rawValue, fingers: 2, time: CACurrentMediaTime()) }
        shot("5-pan")
        await gesture(steps: 60) { receiver.sendMagnify(phase: $0.rawValue, magnification: $0 == .changed ? 0.01 : 0, time: CACurrentMediaTime()) }
        shot("6-zoom")
        await gesture(steps: 60) { receiver.sendRotate(phase: $0.rawValue, rotation: $0 == .changed ? 0.5 : 0, time: CACurrentMediaTime()) }
        shot("7-turn")
        await gesture(steps: 60) {
            let on = $0 == .changed
            receiver.sendScroll(dx: on ? -1.5 : 0, dy: on ? -1 : 0, phase: $0.rawValue, fingers: 2, time: CACurrentMediaTime())
            receiver.sendMagnify(phase: $0.rawValue, magnification: on ? -0.01 : 0, time: CACurrentMediaTime())
            receiver.sendRotate(phase: $0.rawValue, rotation: on ? -0.5 : 0, time: CACurrentMediaTime())
        }
        shot("8-together")
        await gesture(steps: 60) { receiver.sendScroll(dx: $0 == .changed ? 3 : 0, dy: 0, phase: $0.rawValue, fingers: 1, time: CACurrentMediaTime()) }
        shot("9-one-finger")
        say("key strip: " + receiver.stripActions.map(\.rawValue).joined(separator: " ")
            + (receiver.allowsInstantInk ? "" : ", no instant ink"))
        say("video frames while navigating: \(lock.withLock { frameAges.count })")
    }

    /// `-selftestSculpt YES`: what a 3D app does with pressure and held keys.
    /// Pauses let a script inside the app note the mesh after every step.
    private func sculpt() async {
        func step(_ name: String, holding key: HostAction? = nil, tool: PencilTool = .pen, y: Double, pressure: Double) async {
            say(String(format: "%.2f ", Date().timeIntervalSince1970) + name)
            if let key { receiver.sendAction(key, phase: .down); try? await Task.sleep(for: .milliseconds(60)) }
            await line(tool: tool) { t in (0.42 + t * 0.14, y, pressure) }
            if let key { receiver.sendAction(key, phase: .up) }
            try? await Task.sleep(for: .milliseconds(1400))
            shot("sculpt-" + name)
        }
        await step("light", y: 0.36, pressure: 0.2)
        await step("hard", y: 0.46, pressure: 1)
        await step("carve", holding: .control, y: 0.56, pressure: 1)
        await step("smooth", holding: .shift, y: 0.46, pressure: 1)
        await step("eraser", tool: .eraser, y: 0.66, pressure: 1)
        for action in [HostAction.undo, .redo, .zoomFit, .brushLarger] {
            say(String(format: "%.2f ", Date().timeIntervalSince1970) + action.rawValue)
            receiver.sendAction(action, phase: .tap)
            try? await Task.sleep(for: .milliseconds(1400))
        }
        shot("sculpt-end")
    }

    private enum Step: String { case began, changed, ended }

    private func gesture(steps: Int, _ send: (Step) -> Void) async {
        send(.began)
        for _ in 0..<steps { send(.changed); try? await Task.sleep(for: .milliseconds(16)) }
        send(.ended)
        try? await Task.sleep(for: .milliseconds(700))
    }

    private func inkArrived() async {
        try? await Task.sleep(for: .milliseconds(250))
        lock.withLock { delays += ghost.takeInkDelays() }
    }

    /// `-selftestRecord <file>`: the pen and every picture change, for
    /// `tools/ink-replay/run.sh`.
    private func startRecording() {
        guard let path = UserDefaults.standard.string(forKey: "selftestRecord") else { return }
        _ = FileManager.default.createFile(atPath: path, contents: nil)
        guard let file = FileHandle(forWritingAtPath: path) else { return }
        lock.withLock {
            guard let size = remote.size else { return }
            var picture = Data(capacity: size.width * size.height * 3)
            remote.read { read in
                for y in 0..<size.height { for x in 0..<size.width {
                    let c = read(x, y) ?? YCbCr(y: 235, cb: 128, cr: 128)
                    picture.append(contentsOf: [UInt8(c.y), UInt8(c.cb), UInt8(c.cr)])
                } }
            }
            file.write(Data("S \(size.width) \(size.height)\n".utf8) + picture)
        }
        recording = file
    }

    nonisolated func record(_ phase: String, x: Double, y: Double, pressure: Double) {
        recording?.write(Data("P \(CACurrentMediaTime()) \(phase) \(x * 2359) \(y * 1639) \(pressure)\n".utf8))
    }

    nonisolated func record(_ update: TileStream.Update) {
        guard let recording else { return }
        var out = Data("T \(CACurrentMediaTime()) \(update.tiles.count)\n".utf8)
        for (i, tile) in update.tiles.enumerated() {
            let r = update.grid.rect(tile), start = update.bytes.startIndex + update.offsets[i]
            out += Data("\(r.x) \(r.y) \(r.w) \(r.h)\n".utf8) + update.bytes[start..<(start + r.w * r.h * 3 / 2)]
        }
        recording.write(out)
    }

    /// The pen at 240 samples a second.
    private func line(seconds: Double = 1, tool: PencilTool = .pen, _ at: (Double) -> (Double, Double, Double)) async {
        let begin = CACurrentMediaTime()
        let last = Int(seconds * 240)
        for i in 0...last {
            let wait = begin + Double(i) / 240 - CACurrentMediaTime()
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            let (x, y, p) = at(Double(i) / Double(last))
            sample(i == 0 ? "down" : i == last ? "up" : "move", x: x, y: y, pressure: max(0.02, p), tool: tool)
        }
    }

    private func shot(_ name: String) {
        guard let folder = UserDefaults.standard.string(forKey: "selftestShots") else { return }
        let image: CGImage? = lock.withLock {
            guard let size = remote.size else { return nil }
            return remote.read { read in
                var rgb = [UInt8](repeating: 255, count: size.width * size.height * 4)
                for y in 0..<size.height {
                    for x in 0..<size.width {
                        guard let c = read(x, y) else { continue }
                        let l = 1.164 * Double(c.y - 16), u = Double(c.cb - 128), v = Double(c.cr - 128)
                        let i = (y * size.width + x) * 4
                        for (k, value) in [l + 1.793 * v, l - 0.213 * u - 0.533 * v, l + 2.112 * u].enumerated() {
                            rgb[i + k] = UInt8(max(0, min(255, value)))
                        }
                    }
                }
                return CGDataProvider(data: Data(rgb) as CFData).flatMap {
                    CGImage(width: size.width, height: size.height, bitsPerComponent: 8, bitsPerPixel: 32,
                            bytesPerRow: size.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                            provider: $0, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
                }
            } ?? nil
        }
        let png = image.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
        try? png?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    // MARK: - The app's window

    private func mainWindow(of app: NSRunningApplication) -> AXUIElement? {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXMainWindowAttribute as CFString, &value) == .success
                || AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value else { return nil }
        return (value as! AXUIElement)
    }

    private func frame(of window: AXUIElement) -> CGRect {
        var position = CGPoint.zero, size = CGSize.zero
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &value) == .success {
            AXValueGetValue(value as! AXValue, .cgPoint, &position)
        }
        if AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &value) == .success {
            AXValueGetValue(value as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: position, size: size)
    }

    /// Twice: a window is held to the size of the display it is leaving.
    private func setFrame(_ frame: CGRect, of window: AXUIElement) {
        for _ in 0..<2 {
            usleep(200_000)
            var origin = frame.origin, size = frame.size
            if let v = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, v) }
            if let v = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, v) }
        }
    }
}
