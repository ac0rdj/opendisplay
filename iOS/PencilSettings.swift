import Foundation

/// What a Pencil button or finger tap does: something here on the iPad, or
/// something the computer does.
enum PencilAssignment: Equatable, Hashable {
    case none
    case eraser          // flip the pen over
    case scrollMode      // switch the Pencil between drawing and scrolling
    case host(HostAction)

    init(rawValue: String) {
        switch rawValue {
        case "eraser": self = .eraser
        case "scrollMode": self = .scrollMode
        default: self = HostAction(rawValue: rawValue).map(PencilAssignment.host) ?? .none
        }
    }

    var rawValue: String {
        switch self {
        case .none: return "none"
        case .eraser: return "eraser"
        case .scrollMode: return "scrollMode"
        case .host(let action): return action.rawValue
        }
    }

    var title: String {
        switch self {
        case .none: return "Nothing"
        case .eraser: return "Switch to eraser"
        case .scrollMode: return "Switch draw / scroll"
        case .host(let action): return action.title
        }
    }

    static let pencilChoices: [PencilAssignment] = [.none, .eraser, .scrollMode] + HostAction.allCases.map(PencilAssignment.host)
    static let fingerChoices: [PencilAssignment] = [.none, .eraser] + HostAction.allCases.filter { !$0.isHold }.map(PencilAssignment.host)
}

/// The Pencil settings, read live from the defaults the Settings screen writes.
enum PencilSettings {
    static let doubleTapKey = "pencilDoubleTap"
    static let squeezeKey = "pencilSqueeze"
    static let twoFingerTapKey = "twoFingerTap"
    static let threeFingerTapKey = "threeFingerTap"
    static let instantInkKey = "instantInk"
    static let fastInputKey = "fastPencilInput"
    static let hidePointerKey = "hidePointerWhileDrawing"
    static let hapticsKey = "pencilHaptics"
    static let stripKey = "showKeyStrip"
    static let fingersNavigateKey = "fingersOnlyNavigate"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            doubleTapKey: PencilAssignment.eraser.rawValue,
            squeezeKey: HostAction.undo.rawValue,
            twoFingerTapKey: HostAction.undo.rawValue,
            threeFingerTapKey: HostAction.redo.rawValue,
            instantInkKey: true,
            fastInputKey: true,
            hidePointerKey: true,
            hapticsKey: true,
            stripKey: true,
            fingersNavigateKey: true,
            PenCurve.keyFirmness: PenCurve.defaultFirmness,
            PenCurve.keyThreshold: 0.0,
        ])
    }

    static func assignment(_ key: String) -> PencilAssignment {
        PencilAssignment(rawValue: UserDefaults.standard.string(forKey: key) ?? "")
    }

    static func isOn(_ key: String) -> Bool { UserDefaults.standard.bool(forKey: key) }

    static var curve: PenCurve {
        PenCurve(firmness: UserDefaults.standard.double(forKey: PenCurve.keyFirmness),
                 threshold: UserDefaults.standard.double(forKey: PenCurve.keyThreshold))
    }
}
