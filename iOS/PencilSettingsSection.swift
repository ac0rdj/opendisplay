import SwiftUI

/// The Pencil part of Settings.
struct PencilSettingsSection: View {
    @AppStorage(PenCurve.keyFirmness) private var firmness = PenCurve.defaultFirmness
    @AppStorage(PenCurve.keyThreshold) private var threshold = 0.0
    @AppStorage(PencilSettings.doubleTapKey) private var doubleTap = PencilAssignment.eraser.rawValue
    @AppStorage(PencilSettings.squeezeKey) private var squeeze = HostAction.undo.rawValue
    @AppStorage(PencilSettings.twoFingerTapKey) private var twoFingerTap = HostAction.undo.rawValue
    @AppStorage(PencilSettings.threeFingerTapKey) private var threeFingerTap = HostAction.redo.rawValue
    @AppStorage(PencilSettings.instantInkKey) private var instantInk = true
    @AppStorage(PencilSettings.fastInputKey) private var fastInput = true
    @AppStorage(PencilSettings.hidePointerKey) private var hidePointer = true
    @AppStorage(PencilSettings.hapticsKey) private var haptics = true
    @AppStorage(PencilSettings.stripKey) private var strip = true
    @AppStorage(PencilSettings.fingersNavigateKey) private var fingersNavigate = true
    @AppStorage(InputCaptureEngine.pencilStartsScrollingKey) private var startsScrolling = false
    @AppStorage(InputCaptureEngine.pencilPredictionKey) private var prediction = false

    var body: some View {
        Section {
            HStack(spacing: 16) {
                CurveView(curve: PenCurve(firmness: firmness, threshold: threshold))
                    .frame(width: 84, height: 84)
                    .accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text("Pen feel")
                    Slider(value: $firmness, in: 0...1) { Text("Pen feel") }
                        minimumValueLabel: { Text("Soft").font(.caption) }
                        maximumValueLabel: { Text("Firm").font(.caption) }
                }
            }
            VStack(alignment: .leading) {
                Text("Ignore lightest touches")
                Slider(value: $threshold, in: 0...0.1) { Text("Ignore lightest touches") }
            }
        } header: {
            Text("Apple Pencil pressure")
        } footer: {
            Text("Soft reaches full pressure with a light hand. Raise the second slider if faint marks appear when you only brush the glass.")
        }

        Section {
            picker("Double-tap", $doubleTap, PencilAssignment.pencilChoices)
            picker("Squeeze", $squeeze, PencilAssignment.pencilChoices)
            Toggle("Haptics on Pencil Pro", isOn: $haptics)
        } header: {
            Text("Apple Pencil buttons")
        } footer: {
            Text("Squeeze needs Apple Pencil Pro. Actions marked hold stay on for as long as you squeeze.")
        }

        Section {
            Toggle("Fingers only navigate", isOn: $fingersNavigate)
            picker("Two-finger tap", $twoFingerTap, PencilAssignment.fingerChoices)
            picker("Three-finger tap", $threeFingerTap, PencilAssignment.fingerChoices)
            Toggle("Key strip", isOn: $strip)
        } header: {
            Text("Fingers")
        } footer: {
            Text("On: one finger pans, two fingers pan, zoom and rotate together, and only the Pencil clicks and draws. Off: a finger tap clicks, and holding still right-clicks.")
        }

        Section {
            Toggle("Hide pointer while drawing", isOn: $hidePointer)
            Toggle("Instant ink", isOn: $instantInk)
            Toggle("Fastest Pencil input", isOn: $fastInput)
            Toggle("Predict on the computer too", isOn: $prediction)
            Toggle("Start in Scroll mode", isOn: $startsScrolling)
        } header: {
            Text("Drawing")
        } footer: {
            Text("The pointer comes back when you move the mouse or trackpad. Some apps, such as Clip Studio Paint, draw a brush cursor of their own; turn that off in the app. Instant ink fills the gap between the computer's line and the Pencil tip in the brush's colour, and disappears as the real line arrives. Predict on the computer sends guesses to the drawing app; they cannot be taken back, so fast turns may overshoot.")
        }
    }

    private func picker(_ title: String, _ value: Binding<String>, _ choices: [PencilAssignment]) -> some View {
        Picker(title, selection: value) {
            ForEach(choices, id: \.self) { Text($0.title).tag($0.rawValue) }
        }
    }
}

/// Force along the bottom, resulting pressure up the side.
private struct CurveView: View {
    let curve: PenCurve

    var body: some View {
        GeometryReader { box in
            Path { path in
                for step in 0...40 {
                    let force = Double(step) / 40
                    let point = CGPoint(x: force * box.size.width,
                                        y: (1 - curve.pressure(force)) * box.size.height)
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}
