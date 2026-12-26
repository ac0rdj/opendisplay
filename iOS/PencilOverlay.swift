import CoreVideo
import QuartzCore
import UIKit

/// Draws the ink the computer has not sent back yet (Shared/GhostInk.swift)
/// over the picture, from the newest real ink to the pen tip.
final class PencilOverlay {
    private let layer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.strokeColor = nil
        layer.zPosition = 5   // above the picture, below the pointer
        layer.actions = ["path": NSNull(), "fillColor": NSNull(),
                         "hidden": NSNull(), "position": NSNull(), "bounds": NSNull()]
        return layer
    }()
    /// Where the picture is in the view, and whether its colours are P3.
    var videoRect: () -> CGRect? = { nil }
    var isP3: () -> Bool = { false }
    var onInkDelays: (([Double]) -> Void)?

    // Shared by the main thread (pen, drawing) and the receiver's (picture).
    private let lock = NSLock()
    private var ghost = GhostInk()
    private var picture = RemotePicture()

    // Main thread.
    private var tip: CGPoint?
    private var link: AnyObject?
    private weak var view: UIView?
    private var activeUntil = 0.0
    private var penDown = false

    func attach(to view: UIView) {
        self.view = view
        view.layer.addSublayer(layer)
        if #available(iOS 18.0, *) {
            // The Pencil's newest samples reach us late in the frame, and the
            // frame they change is shown one refresh sooner.
            let link = UIUpdateLink(view: view)
            link.addAction(to: .beforeCATransactionCommit) { [weak self] _, _ in self?.draw() }
            link.isEnabled = true
            self.link = link
        } else {
            let link = CADisplayLink(target: Tick { [weak self] in self?.draw() }, selector: #selector(Tick.fire))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    deinit { if let link = link as? CADisplayLink { link.invalidate() } }

    // MARK: Picture (receiver queue)

    func pictureChanged(_ buffer: CVPixelBuffer) {
        update { $0.setVideoFrame(buffer) }
    }

    func pictureChanged(_ tiles: TileStream.Update) {
        update { $0.apply(tiles) }
    }

    private func update(_ change: (inout RemotePicture) -> Void) {
        lock.lock(); defer { lock.unlock() }
        change(&picture)
        let now = CACurrentMediaTime()
        picture.read { read in ghost.pictureChanged(at: now, read: read) }
    }

    // MARK: Pen (main thread)

    /// A real sample, normalized to the picture. `inks` is false in apps where
    /// a line drawn ahead would be wrong; the fast pen path stays on there.
    func pen(_ phase: String, x: Double, y: Double, pressure: Double, time: TimeInterval, inks: Bool = true) {
        setActive()
        lock.lock(); defer { lock.unlock() }
        guard inks || penDown, let size = picture.size, PencilSettings.isOn(PencilSettings.instantInkKey) else { return }
        let point = CGPoint(x: x * Double(size.width - 1), y: y * Double(size.height - 1))
        picture.read { read in
            switch phase {
            case "down": ghost.begin(at: point, time: time, pressure: pressure, read: read)
            case "move": ghost.add(point, time: time, pressure: pressure, read: read)
            default: ghost.end()
            }
        }
        penDown = phase == "down" || phase == "move"
        tip = point
    }

    /// Where UIKit expects the pen at the next refresh. Never sent anywhere.
    func predicted(x: Double, y: Double) {
        guard let size = lock.withLock({ picture.size }) else { return }
        tip = CGPoint(x: x * Double(size.width - 1), y: y * Double(size.height - 1))
    }

    /// The stroke is not ink after all (cancelled).
    func cancel() {
        lock.withLock { ghost.cancel() }
        penDown = false
    }

    private func setActive() {
        activeUntil = CACurrentMediaTime() + 0.5
        setLinkRunning(true)
    }

    private var running = false
    private func setLinkRunning(_ on: Bool) {
        guard on != running else { return }
        running = on
        if #available(iOS 18.0, *), let link = link as? UIUpdateLink {
            let fast = PencilSettings.isOn(PencilSettings.fastInputKey)
            link.wantsLowLatencyEventDispatch = on && fast
            link.wantsImmediatePresentation = on && fast
            link.requiresContinuousUpdates = on
        } else if let link = link as? CADisplayLink {
            link.isPaused = !on
        }
    }

    private func draw() {
        guard running else { return }
        let now = CACurrentMediaTime()
        lock.lock()
        let ink = ghost.ink(at: now, tip: tip)
        let size = picture.size
        let delays = penDown ? [] : ghost.takeInkDelays()
        lock.unlock()
        if !delays.isEmpty { onInkDelays?(delays) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if let ink, let size, let rect = videoRect() {
            let scale = rect.width / CGFloat(size.width)
            let c = ink.colour.rgb
            let space = CGColorSpace(name: isP3() ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
            layer.path = Self.outline(ink) {
                CGPoint(x: rect.minX + ($0.x + 0.5) * scale, y: rect.minY + ($0.y + 0.5) * scale)
            } radius: { $0 / 2 * scale }
            layer.fillColor = CGColor(colorSpace: space, components: [c.r, c.g, c.b, 1])
            layer.isHidden = false
        } else {
            layer.isHidden = true
        }
        if !penDown, now > activeUntil { setLinkRunning(false) }
    }

    /// A line that swells and thins: a disc at every point and the strip
    /// between each two. All wind the same way, so overlaps stay filled.
    private static func outline(_ ink: GhostInk.Ink, at place: (CGPoint) -> CGPoint,
                                radius: (Double) -> CGFloat) -> CGPath {
        let path = CGMutablePath()
        var last: (at: CGPoint, r: CGFloat)?
        for (point, width) in zip(ink.points, ink.widths) {
            let p = place(point), r = radius(width)
            path.addArc(center: p, radius: r, startAngle: 0, endAngle: -2 * .pi, clockwise: true)
            path.closeSubpath()
            if let a = last {
                let dx = p.x - a.at.x, dy = p.y - a.at.y, length = hypot(dx, dy)
                if length > 0.01 {
                    let nx = -dy / length, ny = dx / length
                    path.addLines(between: [CGPoint(x: a.at.x + nx * a.r, y: a.at.y + ny * a.r),
                                            CGPoint(x: p.x + nx * r, y: p.y + ny * r),
                                            CGPoint(x: p.x - nx * r, y: p.y - ny * r),
                                            CGPoint(x: a.at.x - nx * a.r, y: a.at.y - ny * a.r)])
                    path.closeSubpath()
                }
            }
            last = (p, r)
        }
        return path
    }

    private final class Tick: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func fire() { action() }
    }
}
