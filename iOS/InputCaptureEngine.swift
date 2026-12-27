import UIKit

// MARK: - Apple Pencil capture

/// Captures Apple Pencil hover and stroke on a host view.
/// Finger touches stay on VideoView's existing `touch` wire path.
final class InputCaptureEngine: NSObject {
    var onPencil: ((_ phase: String, _ x: Double, _ y: Double,
                    _ pressure: Double, _ azimuth: Double, _ altitude: Double,
                    _ roll: Double, _ tool: PencilTool,
                    _ touchTime: TimeInterval, _ predicted: Bool, _ strokePredicts: Bool) -> Void)?
    var onProximity: ((_ entering: Bool, _ x: Double, _ y: Double, _ tool: PencilTool) -> Void)?
    /// UIKit's guess at the next position, for the iPad's own ink only.
    var onLocalPrediction: ((_ x: Double, _ y: Double) -> Void)?
    /// UIKit took the stroke back (a system gesture, a call).
    var onStrokeCancelled: (() -> Void)?
    var onHostAction: ((HostAction, HostAction.Phase) -> Void)?
    /// Called when Apple Pencil double-tap flips the tool.
    var onToolChanged: ((PencilTool) -> Void)?
    /// Whether the connected Mac takes the eraser (`welcome.input` has "eraser").
    var canSwitchTool: () -> Bool = { false }

    /// Settings: the mode the Pencil starts in (false = Draw).
    static let pencilStartsScrollingKey = "pencilStartsScrolling"
    /// Settings: send UIKit's predicted Pencil sample after each move. Read
    /// live; `-pencilPrediction YES|NO` on the command line overrides it.
    static let pencilPredictionKey = "pencilPrediction"
    /// Whether the stroke in progress sends predictions under the probe's
    /// per-stroke alternation (`-pencilProbePredictAlternate YES`, real mode).
    private var alternateStrokePredicts = false
    private var strokeCount = 0
    /// Scroll mode: the Pencil takes the finger rules (drag scrolls, tap
    /// clicks, hold then drag presses). Draw mode: it is a tablet pen.
    /// Squeeze (Apple Pencil Pro) switches.
    private(set) var pencilScrolls = UserDefaults.standard.bool(forKey: pencilStartsScrollingKey)
    /// Called when squeeze switches the mode (true = Scroll).
    var onPencilModeChanged: ((Bool) -> Void)?
    /// Whether the connected Mac has the touchscreen rules Scroll mode needs.
    var canScroll: () -> Bool = { false }

    /// True while at least one pen contact is on the glass (palm rejection).
    var hasActivePen: Bool { !activePens.isEmpty }

    /// Map a point in the host view to normalized video coordinates.
    var normalize: ((CGPoint) -> (x: Double, y: Double)?)?

    private weak var hostView: UIView?
    private var activePens: Set<UInt64> = []
    private var proximityActive = false
    /// The Pencil end in use. Double-tap or squeeze flips it, as in iPad
    /// drawing apps; the Mac sees a pen flipped over to its eraser.
    private(set) var tool = PencilTool.pen
    /// A flip asked for mid-stroke, applied at the lift.
    private var pendingFlip = false
    private var lastPoint: (x: Double, y: Double) = (0.5, 0.5)

    /// The tool on the wire: the pen unless this Mac knows the eraser.
    private var wireTool: PencilTool { canSwitchTool() ? tool : .pen }

    func install(on view: UIView) {
        hostView = view
        view.isMultipleTouchEnabled = true

        // Hover tilt/azimuth on the recognizer is iOS 16.4. Pencil hover needs
        // an M2 iPad Pro or newer, which never runs anything older, so
        // skipping the recognizer below 16.4 loses nothing on those devices.
        if #available(iOS 16.4, *) {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(hoverChanged(_:)))
            hover.allowedTouchTypes = [UITouch.TouchType.pencil.rawValue as NSNumber]
            view.addGestureRecognizer(hover)
        }
        if #available(iOS 17.5, *) { feedback = UICanvasFeedbackGenerator(view: view) }
        let interaction = UIPencilInteraction()
        interaction.delegate = self
        view.addInteraction(interaction)
    }

    /// Tablet pressure over the Pencil's whole range: force over its maximum
    /// (~4.17), taken across the glass, through the user's curve.
    private func pressure(_ touch: UITouch) -> Double {
        let maximum = touch.maximumPossibleForce
        guard maximum > 0 else { return 0 }
        let force = min(max(Double(touch.force / maximum), 0), 1)
        let pressure = curve.pressure(PenCurve.perpendicular(force: force, altitude: Double(touch.altitudeAngle)))
        return penForce.pressure(pressure, force: force,
                                 estimated: touch.estimatedPropertiesExpectingUpdates.contains(.force), at: touch.timestamp)
    }

    /// UIKit has the Pencil's own readings for samples it estimated.
    func readingsArrived(_ touches: Set<UITouch>) {
        let now = CACurrentMediaTime()
        for touch in touches where touch.type == .pencil && !touch.estimatedPropertiesExpectingUpdates.contains(.force) {
            penForce.readingArrived(at: now)
            forceLog.update(touch, at: now)
        }
    }

    private var penForce = PenForce()
    private let forceLog = PencilForceLog()
    private var curve = PencilSettings.curve

    /// Barrel roll in radians: Apple Pencil Pro on iPadOS 17.5+, else 0.
    private static func roll(_ touch: UITouch) -> Double {
        if #available(iOS 17.5, *) { return Double(touch.rollAngle) }
        return 0
    }

    @objc private func hoverChanged(_ gr: UIHoverGestureRecognizer) {
        guard #available(iOS 16.4, *) else { return }
        guard activePens.isEmpty, let view = hostView else { return }
        guard let n = normalize?(gr.location(in: view)) else { return }
        lastPoint = n
        switch gr.state {
        case .began:
            openProximity(x: n.x, y: n.y)
            fallthrough
        case .changed:
            let azimuth = Double(gr.azimuthAngle(in: view))
            let altitude = Double(gr.altitudeAngle)
            var roll = 0.0
            if #available(iOS 17.5, *) { roll = Double(gr.rollAngle) }
            onPencil?("hover", n.x, n.y, 0, azimuth, altitude, roll, wireTool,
                      CACurrentMediaTime(), false, false)
        case .ended, .cancelled, .failed:
            guard activePens.isEmpty else { return }
            closeProximity(x: n.x, y: n.y)
        default:
            break
        }
    }

    func handle(_ touches: Set<UITouch>, event: UIEvent?, ended: Bool) {
        guard hostView != nil else { return }
        for touch in touches where touch.type == .pencil {
            emitPen(touch, event: event, ended: ended)
        }
    }

    private func openProximity(x: Double, y: Double) {
        guard !proximityActive else { return }
        proximityActive = true
        onProximity?(true, x, y, wireTool)
    }

    private func closeProximity(x: Double, y: Double) {
        guard proximityActive else { return }
        proximityActive = false
        onProximity?(false, x, y, wireTool)
    }

    private func emitPen(_ touch: UITouch, event: UIEvent?, ended: Bool) {
        guard let view = hostView else { return }
        let id = UInt64(bitPattern: Int64(ObjectIdentifier(touch).hashValue))
        let loc = touch.location(in: view)
        guard let n = normalize?(loc) else { return }
        let (nx, ny) = (n.x, n.y)
        lastPoint = n

        let starting = !ended && !activePens.contains(id)
        if starting {
            curve = PencilSettings.curve
            penForce = PenForce()
            forceLog.begin(at: touch.timestamp)
        }
        let pressure = starting ? self.pressure(touch) : 0
        if starting { forceLog.add(touch, sent: pressure) }
        let azimuth = Double(touch.azimuthAngle(in: view))
        let altitude = Double(touch.altitudeAngle)
        let roll = Self.roll(touch)

        let alternates = PencilProbe.predictAlternates
        if !ended && !activePens.contains(id) {
            activePens.insert(id)
            if alternates {
                strokeCount += 1
                alternateStrokePredicts = strokeCount % 2 == 1   // on, off, on, ...
            }
            openProximity(x: nx, y: ny)
            onPencil?("down", nx, ny, pressure, azimuth, altitude, roll, wireTool,
                      touch.timestamp, false, predicting(alternates))
            return
        }

        if !ended {
            let predicts = predicting(alternates)
            let guess = event?.predictedTouches(for: touch)?.last
            for c in event?.samples(for: touch) ?? [touch] {
                guard let cn = normalize?(c.location(in: view)) else { continue }
                let pressure = self.pressure(c)
                forceLog.add(c, sent: pressure)
                onPencil?("move", cn.x, cn.y, pressure,
                          Double(c.azimuthAngle(in: view)), Double(c.altitudeAngle),
                          Self.roll(c), wireTool, c.timestamp, false, predicts)
            }
            // UIKit's guess for ~1 frame ahead, sent as a move flagged
            // predicted. The Mac can't take it back; the next real sample
            // corrects the pointer. Never on down, up or hover.
            if let guess, let at = normalize?(guess.location(in: view)) { onLocalPrediction?(at.x, at.y) }
            if predicts, let p = guess,
               let pn = normalize?(p.location(in: view)) {
                // A guess about later must not count as time gone by.
                let real = penForce
                let pressure = self.pressure(p)
                penForce = real
                onPencil?("move", pn.x, pn.y, pressure,
                          Double(p.azimuthAngle(in: view)), Double(p.altitudeAngle),
                          Self.roll(p), wireTool, p.timestamp, true, true)
            }
            return
        }

        defer { activePens.remove(id) }
        forceLog.end()
        onPencil?("up", nx, ny, 0, azimuth, altitude, roll, wireTool,
                  touch.timestamp, false, predicting(alternates))
        if touch.phase == .cancelled { onStrokeCancelled?() }
        closeProximity(x: nx, y: ny)
        if pendingFlip {
            pendingFlip = false
            DispatchQueue.main.async { [weak self] in self?.flipTool() }
        }
    }

    /// UICanvasFeedbackGenerator (iOS 17.5): a tick in Apple Pencil Pro.
    private var feedback: AnyObject?

    private func tick() {
        guard #available(iOS 17.5, *), PencilSettings.isOn(PencilSettings.hapticsKey),
              let feedback = feedback as? UICanvasFeedbackGenerator, let view = hostView else { return }
        feedback.alignmentOccurred(at: CGPoint(x: lastPoint.x * view.bounds.width, y: lastPoint.y * view.bounds.height))
    }

    /// Runs an assignment once.
    func perform(_ assignment: PencilAssignment) {
        switch assignment {
        case .none: break
        case .eraser: requestFlip()
        case .scrollMode: switchScrollMode()
        case .host(let action):
            tick()
            if action.isHold { toggleHold(action) } else { onHostAction?(action, .tap) }
        }
    }

    /// A double-tap has no release, so on a hold action it switches it on and
    /// the next one switches it off.
    private var latched: HostAction?
    private func toggleHold(_ action: HostAction) {
        if let held = latched {
            latched = nil
            onHostAction?(held, .up)
            if held == action { return }
        }
        latched = action
        onHostAction?(action, .down)
    }

    private var squeezed: HostAction?
    fileprivate func squeeze(began: Bool, ended: Bool) {
        let assignment = PencilSettings.assignment(PencilSettings.squeezeKey)
        if case .host(let action) = assignment, action.isHold {
            if began, squeezed == nil {
                squeezed = action
                tick()
                onHostAction?(action, .down)
            }
        } else if ended {
            perform(assignment)
        }
        if ended, let action = squeezed {
            squeezed = nil
            onHostAction?(action, .up)
        }
    }

    private func switchScrollMode() {
        guard canScroll() else { return }
        pencilScrolls.toggle()
        tick()
        Log.info("pencil mode: \(pencilScrolls ? "scroll" : "draw")")
        onPencilModeChanged?(pencilScrolls)
    }

    /// Whether this stroke predicts: the setting, read live, or the probe's
    /// alternation when that is on.
    private func predicting(_ alternates: Bool) -> Bool {
        alternates ? alternateStrokePredicts : UserDefaults.standard.bool(forKey: Self.pencilPredictionKey)
    }

    /// Double-tap. Mid-stroke the flip waits for the lift, so a stroke never
    /// changes ends halfway.
    fileprivate func requestFlip() {
        guard canSwitchTool() else { return }
        if hasActivePen { pendingFlip.toggle(); return }
        flipTool()
    }

    private func flipTool() {
        tool = tool == .pen ? .eraser : .pen
        tick()
        Log.info("pencil tool: \(tool.rawValue) (double-tap)")
        onToolChanged?(tool)
        // Hovering: re-announce proximity so the Mac flips the stylus now,
        // and the app's cursor shows the eraser before it touches.
        if proximityActive { onProximity?(true, lastPoint.x, lastPoint.y, wireTool) }
    }
}

extension InputCaptureEngine: UIPencilInteractionDelegate {
    /// iPadOS 17.5+ (Apple Pencil 2 and Pro).
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction,
                           didReceiveTap tap: UIPencilInteraction.Tap) {
        doubleTapped()
    }

    /// Before iPadOS 17.5. Later systems call the method above instead.
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        if #available(iOS 17.5, *) { return }
        doubleTapped()
    }

    private func doubleTapped() {
        guard UIPencilInteraction.preferredTapAction != .ignore else { return }
        perform(PencilSettings.assignment(PencilSettings.doubleTapKey))
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction,
                           didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard UIPencilInteraction.preferredSqueezeAction != .ignore else { return }
        self.squeeze(began: squeeze.phase == .began,
                     ended: squeeze.phase == .ended || squeeze.phase == .cancelled)
    }
}
