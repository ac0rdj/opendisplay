import UIKit

/// The buttons beside a pen display: undo, held Shift, brush size. Floats over
/// the picture; drag it by the grip, and it keeps to the nearer side.
final class KeyStripView: UIView {
    private static let positionKey = "keyStripPosition"
    private static let sideKey = "keyStripOnRight"
    private static let foldedKey = "keyStripFolded"

    var onAction: ((HostAction, HostAction.Phase) -> Void)?

    private let stack = UIStackView()
    private let grip = UIButton(type: .system)
    private var buttons: [(HostAction, UIButton)] = []
    private var folded = UserDefaults.standard.bool(forKey: foldedKey)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.13, alpha: 0.86)
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        layer.zPosition = 15
        stack.axis = .vertical
        addSubview(stack)

        grip.setImage(UIImage(systemName: "line.3.horizontal"), for: .normal)
        grip.tintColor = UIColor(white: 1, alpha: 0.55)
        grip.accessibilityLabel = "Key strip"
        grip.accessibilityHint = "Tap to fold, drag to move"
        grip.addTarget(self, action: #selector(toggleFold), for: .touchUpInside)
        grip.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        size(grip)
        stack.addArrangedSubview(grip)

        show(HostAction.usualStrip)
    }

    /// The buttons for the app in front. Held keys are let go first: their
    /// button may be about to disappear.
    func show(_ actions: [HostAction]) {
        guard actions != buttons.map(\.0) else { return }
        releaseAll()
        for (_, button) in buttons { button.removeFromSuperview() }
        buttons = []
        for action in actions {
            let button = UIButton(type: .system)
            button.setImage(UIImage(systemName: action.symbol), for: .normal)
            button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 19, weight: .medium), forImageIn: .normal)
            button.tintColor = .white
            button.layer.cornerRadius = 10
            button.accessibilityLabel = action.title
            button.addTarget(self, action: #selector(pressed(_:)), for: .touchDown)
            button.addTarget(self, action: #selector(released(_:)),
                             for: [.touchUpInside, .touchUpOutside, .touchCancel])
            size(button)
            stack.addArrangedSubview(button)
            buttons.append((action, button))
        }
        applyFold()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func size(_ button: UIButton) {
        button.widthAnchor.constraint(equalToConstant: 48).isActive = true
        button.heightAnchor.constraint(equalToConstant: button === grip ? 32 : 48).isActive = true
    }

    /// Lay out inside `bounds`, at the remembered height and side.
    func place(in bounds: CGRect, insets: UIEdgeInsets) {
        let size = stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let right = UserDefaults.standard.bool(forKey: Self.sideKey)
        let part = UserDefaults.standard.object(forKey: Self.positionKey) as? Double ?? 0.5
        let room = max(bounds.height - insets.top - insets.bottom - size.height - 16, 0)
        frame = CGRect(x: right ? bounds.maxX - insets.right - size.width - 8 : insets.left + 8,
                       y: insets.top + 8 + room * part, width: size.width, height: size.height)
        stack.frame = CGRect(origin: .zero, size: size)
    }

    /// Let go of anything held, for when the strip goes away under a finger.
    func releaseAll() {
        for (action, button) in buttons where action.isHold && button.isSelected { released(button) }
    }

    private func action(of button: UIButton) -> HostAction? { buttons.first { $0.1 === button }?.0 }

    @objc private func pressed(_ button: UIButton) {
        guard let action = action(of: button) else { return }
        button.backgroundColor = UIColor(white: 1, alpha: 0.22)
        button.isSelected = action.isHold
        onAction?(action, action.isHold ? .down : .tap)
    }

    @objc private func released(_ button: UIButton) {
        button.backgroundColor = nil
        guard let action = action(of: button), action.isHold, button.isSelected else { return }
        button.isSelected = false
        onAction?(action, .up)
    }

    @objc private func toggleFold() {
        folded.toggle()
        UserDefaults.standard.set(folded, forKey: Self.foldedKey)
        releaseAll()
        applyFold()
        superview?.setNeedsLayout()
    }

    private func applyFold() {
        for (_, button) in buttons { button.isHidden = folded }
        grip.accessibilityValue = folded ? "Folded" : "Open"
    }

    @objc private func drag(_ pan: UIPanGestureRecognizer) {
        guard let parent = superview else { return }
        let move = pan.translation(in: parent)
        pan.setTranslation(.zero, in: parent)
        center = CGPoint(x: center.x + move.x, y: center.y + move.y)
        guard pan.state == .ended || pan.state == .cancelled else { return }
        let insets = parent.safeAreaInsets
        let room = parent.bounds.height - insets.top - insets.bottom - bounds.height - 16
        UserDefaults.standard.set(center.x > parent.bounds.midX, forKey: Self.sideKey)
        UserDefaults.standard.set(room > 0 ? min(max((frame.minY - insets.top - 8) / room, 0), 1) : 0,
                                  forKey: Self.positionKey)
        UIView.animate(withDuration: 0.2) { self.place(in: parent.bounds, insets: insets) }
    }
}
