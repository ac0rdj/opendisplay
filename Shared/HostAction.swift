import Foundation

/// Something the iPad asks the computer to do for the pen hand: an undo, a
/// held Shift. The wire carries the meaning and each computer picks the keys,
/// so undo is ⌘Z on a Mac and Ctrl+Z on Windows.
enum HostAction: String, CaseIterable {
    case undo, redo, rightClick
    case pan, eyedropper, shift, command, option, control
    case brushSmaller, brushLarger, brushTool, eraserTool
    case zoomIn, zoomOut, zoomFit
    case deselect, copy, paste, save, delete, escape

    static let messageType = "action"
    /// Sender to receiver: the `actions` for the app in front. Empty: the usual.
    static let stripType = "strip"
    static let usualStrip: [HostAction] = [.undo, .redo, .shift, .option, .command, .pan, .brushLarger, .brushSmaller]
    /// `welcome.input` entry.
    static let feature = "action"

    /// Held for as long as the control is; the others happen once.
    var isHold: Bool {
        switch self {
        case .pan, .eyedropper, .shift, .command, .option, .control: return true
        default: return false
        }
    }

    enum Phase: String { case tap, down, up }

    var title: String {
        switch self {
        case .undo: return "Undo"
        case .redo: return "Redo"
        case .rightClick: return "Right click"
        case .pan: return "Pan (hold Space)"
        case .eyedropper: return "Eyedropper (hold Option)"
        case .shift: return "Shift"
        case .command: return "Command"
        case .option: return "Option"
        case .control: return "Control"
        case .brushSmaller: return "Smaller brush"
        case .brushLarger: return "Larger brush"
        case .brushTool: return "Brush tool (B)"
        case .eraserTool: return "Eraser tool (E)"
        case .zoomIn: return "Zoom in"
        case .zoomOut: return "Zoom out"
        case .zoomFit: return "Fit to screen"
        case .deselect: return "Deselect"
        case .copy: return "Copy"
        case .paste: return "Paste"
        case .save: return "Save"
        case .delete: return "Delete"
        case .escape: return "Escape"
        }
    }

    var symbol: String {
        switch self {
        case .undo: return "arrow.uturn.backward"
        case .redo: return "arrow.uturn.forward"
        case .rightClick: return "contextualmenu.and.cursorarrow"
        case .pan: return "hand.draw"
        case .eyedropper: return "eyedropper"
        case .shift: return "shift"
        case .command: return "command"
        case .option: return "option"
        case .control: return "control"
        case .brushSmaller: return "minus.circle"
        case .brushLarger: return "plus.circle"
        case .brushTool: return "paintbrush.pointed"
        case .eraserTool: return "eraser"
        case .zoomIn: return "plus.magnifyingglass"
        case .zoomOut: return "minus.magnifyingglass"
        case .zoomFit: return "arrow.up.left.and.down.right.magnifyingglass"
        case .deselect: return "rectangle.dashed"
        case .copy: return "doc.on.doc"
        case .paste: return "doc.on.clipboard"
        case .save: return "square.and.arrow.down"
        case .delete: return "delete.left"
        case .escape: return "escape"
        }
    }
}
