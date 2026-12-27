import UIKit

/// One log line per stroke: what force the Pencil gave, how much of it was an
/// estimate, and how far the estimates were from the readings that followed.
final class PencilForceLog {
    private var forces: [Double] = [], sent: [Double] = []
    private var guesses: [NSNumber: (force: Double, time: TimeInterval)] = [:]
    private var errors: [Double] = [], waits: [Double] = []
    private var began: TimeInterval = 0, firstReading: Double?, estimated = 0

    func begin(at time: TimeInterval) {
        write()
        began = time
    }

    func add(_ touch: UITouch, sent pressure: Double) {
        forces.append(touch.force / max(touch.maximumPossibleForce, 0.001))
        sent.append(pressure)
        guard touch.estimatedPropertiesExpectingUpdates.contains(.force) else { return }
        estimated += 1
        if let index = touch.estimationUpdateIndex { guesses[index] = (forces[forces.count - 1], touch.timestamp) }
    }

    func update(_ touch: UITouch, at now: TimeInterval) {
        guard let index = touch.estimationUpdateIndex, let guess = guesses.removeValue(forKey: index) else { return }
        errors.append(abs(touch.force / max(touch.maximumPossibleForce, 0.001) - guess.force))
        waits.append((now - guess.time) * 1000)
        if firstReading == nil { firstReading = (now - began) * 1000 }
    }

    /// Readings still come after the lift, so a stroke is written a little later.
    func end() {
        let mine = began
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            if let self, self.began == mine { self.write() }
        }
    }

    private func write() {
        if forces.count > 3 {
            func at(_ v: [Double], _ share: Double) -> Double { v.isEmpty ? .nan : v.sorted()[Int(Double(v.count - 1) * share)] }
            func range(_ v: [Double]) -> String { String(format: "%.2f/%.2f/%.2f", at(v, 0.05), at(v, 0.5), at(v, 0.95)) }
            Log.info("pencil force: \(forces.count) samples, \(estimated) estimated, \(errors.count) readings, first after "
                + String(format: "%.0f ms, then %.0f ms late, ", firstReading ?? .nan, at(waits, 0.5))
                + String(format: "estimate off by %.3f p95 %.3f; ", at(errors, 0.5), at(errors, 0.95))
                + "force low/mid/high \(range(forces)), sent \(range(sent))")
        }
        forces = []; sent = []; guesses = [:]; errors = []; waits = []
        firstReading = nil; estimated = 0
    }
}
