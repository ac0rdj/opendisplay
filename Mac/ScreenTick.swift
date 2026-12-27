import CoreVideo
import Foundation

/// Calls back about 120 times a second in step with a display's refresh, so
/// every frame an app draws gets the same number of calls. A plain timer runs
/// against the refresh, and now and then a frame gets one more or one less.
final class ScreenTick {
    private var link: CVDisplayLink?
    private let queue: DispatchQueue
    private let action: () -> Void

    init(display: CGDirectDisplayID, queue: DispatchQueue, action: @escaping () -> Void) {
        self.queue = queue
        self.action = action
        var link: CVDisplayLink?
        CVDisplayLinkCreateWithCGDisplay(display, &link)
        self.link = link
    }

    /// False when the display has no refresh to follow.
    func start() -> Bool {
        guard let link else { return false }
        let set = CVDisplayLinkSetOutputHandler(link) { [weak self] _, now, _, _, _ in
            guard let self else { return kCVReturnSuccess }
            let rate = now.pointee.videoTimeScale, period = now.pointee.videoRefreshPeriod
            let seconds = rate > 0 && period > 0 ? Double(period) / Double(rate) : 1.0 / 60
            // In the middle of each part, clear of the moment apps wake up.
            let parts = max(Int((seconds * 120).rounded()), 1)
            for k in 0..<parts {
                let wait = seconds * (Double(k) + 0.5) / Double(parts)
                self.queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.action() }
            }
            return kCVReturnSuccess
        }
        return set == kCVReturnSuccess && CVDisplayLinkStart(link) == kCVReturnSuccess
    }

    func stop() { if let link { CVDisplayLinkStop(link) } }

    deinit { stop() }
}
