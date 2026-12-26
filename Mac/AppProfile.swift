import AppKit

/// What the app in front expects from fingers and shortcuts. Most drawing apps
/// agree with the Mac's trackpad: two fingers move the canvas. 3D apps do not.
struct AppProfile {
    /// Two fingers pan only while Shift is down; a plain scroll orbits. It must
    /// be the real key: Blender ignores the flag on the scroll itself.
    var panHoldsShift = false
    /// A twist would roll the horizon, and a pinch always twists a little.
    var ignoresTurn = false
    /// Command-Z arrives as a bare Z unless the Command key itself goes down.
    var needsRealModifiers = false
    /// The app never learns that the eraser is down, but erases or carves with
    /// Control held.
    var erasesWithControl = false
    /// Whether a pen line may be drawn ahead of the app's own. On a 3D model
    /// it would run past the edge, where no paint can go.
    var allowsInstantInk = true
    /// Shortcuts that differ from the usual ones.
    var keys: [HostAction: HostActionKeys.Stroke] = [:]
    /// Shortcuts whose usual key does something else here.
    var without: Set<HostAction> = []
    /// The buttons that make sense on the iPad's key strip; nil for its own.
    var strip: [HostAction]?

    static let standard = AppProfile()

    /// One finger orbits, two pan and zoom, the pen sculpts.
    static let blender = AppProfile(
        panHoldsShift: true, ignoresTurn: true, needsRealModifiers: true, erasesWithControl: true, allowsInstantInk: false,
        keys: [
            // Command-D copies the object.
            .deselect: .init(key: 0, flags: .maskAlternate),
            .zoomIn: .init(key: 69), .zoomOut: .init(key: 78),
            // View Selected: when sculpting, the last stroke becomes the centre to orbit.
            .zoomFit: .init(key: 65),
        ],
        // Space plays the timeline; B and E are other tools.
        without: [.pan, .eyedropper, .brushTool, .eraserTool],
        // Shift smooths, Control carves in instead of building up.
        strip: [.undo, .redo, .shift, .control, .brushLarger, .brushSmaller, .zoomFit])

    static func of(_ bundleID: String?) -> AppProfile {
        bundleID == "org.blenderfoundation.blender" ? .blender : .standard
    }

    func stroke(for action: HostAction) -> HostActionKeys.Stroke? {
        without.contains(action) ? nil : keys[action] ?? HostActionKeys.stroke(for: action)
    }
}

/// Follows the app in front, so no input event has to ask for it.
final class FrontApp {
    static let shared = FrontApp()
    static let changed = Notification.Name("FrontAppProfileChanged")

    private let lock = NSLock()
    private var current = AppProfile.standard
    private var bundleID: String?
    var profile: AppProfile { lock.withLock { current } }

    private init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { [weak self] note in
            self?.follow(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }
        follow(NSWorkspace.shared.frontmostApplication)
    }

    private func follow(_ app: NSRunningApplication?) {
        let isNew: Bool = lock.withLock {
            guard bundleID != app?.bundleIdentifier else { return false }
            bundleID = app?.bundleIdentifier
            let before = current.strip
            current = .of(bundleID)
            return before != current.strip
        }
        if isNew { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }
}
