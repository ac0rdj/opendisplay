import CoreGraphics
import Foundation

/// The Mac's keys for each HostAction, posted as if typed on a keyboard.
enum HostActionKeys {
    struct Stroke: Equatable {
        let key: CGKeyCode
        var flags: CGEventFlags = []
    }

    /// Nil for the actions that are not keys.
    static func stroke(for action: HostAction) -> Stroke? {
        switch action {
        case .undo: return Stroke(key: 6, flags: .maskCommand)
        case .redo: return Stroke(key: 6, flags: [.maskCommand, .maskShift])
        case .rightClick: return nil
        case .pan: return Stroke(key: 49)
        case .eyedropper, .option: return Stroke(key: 58, flags: .maskAlternate)
        case .shift: return Stroke(key: 56, flags: .maskShift)
        case .command: return Stroke(key: 55, flags: .maskCommand)
        case .control: return Stroke(key: 59, flags: .maskControl)
        case .brushSmaller: return Stroke(key: 33)
        case .brushLarger: return Stroke(key: 30)
        case .brushTool: return Stroke(key: 11)
        case .eraserTool: return Stroke(key: 14)
        case .zoomIn: return Stroke(key: 24, flags: .maskCommand)
        case .zoomOut: return Stroke(key: 27, flags: .maskCommand)
        case .zoomFit: return Stroke(key: 29, flags: .maskCommand)
        case .deselect: return Stroke(key: 2, flags: .maskCommand)
        case .copy: return Stroke(key: 8, flags: .maskCommand)
        case .paste: return Stroke(key: 9, flags: .maskCommand)
        case .save: return Stroke(key: 1, flags: .maskCommand)
        case .delete: return Stroke(key: 51)
        case .escape: return Stroke(key: 53)
        }
    }

    static func isModifier(_ action: HostAction) -> Bool {
        switch action {
        case .eyedropper, .shift, .command, .option, .control: return true
        default: return false
        }
    }

    static func modifiers(in flags: CGEventFlags) -> [Stroke] {
        [.control, .option, .shift, .command].compactMap(stroke(for:)).filter { flags.contains($0.flags) }
    }

    /// The modifiers that belong on a pen event, wherever they are held.
    static let penModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
}

/// Which iPad controls are held, so a tap carries the held modifiers and a
/// lost connection never leaves Shift stuck down.
struct HeldActions {
    private(set) var held: [HostAction] = []

    var flags: CGEventFlags {
        held.filter(HostActionKeys.isModifier).reduce(into: []) {
            $0.formUnion(HostActionKeys.stroke(for: $1)?.flags ?? [])
        }
    }

    /// False when it was already down.
    mutating func press(_ action: HostAction) -> Bool {
        guard !held.contains(action) else { return false }
        held.append(action)
        return true
    }

    mutating func release(_ action: HostAction) -> Bool {
        guard let i = held.firstIndex(of: action) else { return false }
        held.remove(at: i)
        return true
    }
}
