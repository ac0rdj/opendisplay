import Foundation

/// Notices when frames queue one refresh too deep in front of the glass.
///
/// Frames arrive as fast as the panel shows them, so one hiccup fills the
/// layer's queue and nothing ever empties it: from then on each frame waits
/// for a buffer to come off the glass, a whole refresh more than it needs.
/// Leaving one frame to be drawn with the next empties it again.
struct PresentQueue {
    /// Waits shorter than this are the ordinary cost of asking for a buffer.
    static let longWait: TimeInterval = 0.0015
    /// This many in a row are a full queue, not one late refresh.
    static let patience = 3
    /// At most one skipped refresh in this long.
    static let rest: TimeInterval = 0.5

    private var waits = 0
    private var skipped = -TimeInterval.infinity

    /// Whether to leave this frame for the next one, given how long the
    /// buffer for it took to come.
    mutating func shouldSkip(waited: TimeInterval, now: TimeInterval) -> Bool {
        waits = waited > Self.longWait ? waits + 1 : 0
        guard waits >= Self.patience, now - skipped >= Self.rest else { return false }
        waits = 0
        skipped = now
        return true
    }
}
