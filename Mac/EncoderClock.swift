import CoreMedia

/// The time the video encoder is told each frame was taken.
///
/// The encoder's rate control saves up the bits a still screen does not
/// use. After 6 s of rest a 72 Mbps session sends 260-400 Mbps, in frames
/// of 800 KB that take twice as long to encode. Drawing is that rest: the
/// tiles carry the picture, then the first pan would stutter. So a pause
/// counts as `longestStep` at most. Nothing reads these times back.
struct EncoderClock {
    static let longestStep = CMTime(value: 1, timescale: 30)
    /// Frames come from two clocks (the capture's and the host's), so a
    /// later frame can carry an earlier time. The encoder needs an order.
    static let shortestStep = CMTime(value: 1, timescale: 1000)

    private var last: (taken: CMTime, told: CMTime)?

    mutating func tell(_ taken: CMTime) -> CMTime {
        guard let last else {
            self.last = (taken, taken)
            return taken
        }
        let step = CMTimeMaximum(Self.shortestStep, CMTimeMinimum(Self.longestStep, taken - last.taken))
        let told = last.told + step
        self.last = (taken, told)
        return told
    }
}
