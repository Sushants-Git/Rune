import Cocoa

/// Says, in the title bar, that an agent you can't see is stuck on you.
///
/// A tab wears its own dot, but a workspace you aren't in shows nowhere until
/// you press ⌘K, so an agent holding a permission prompt in one could sit there
/// for an hour. Only for `blocked`: one that merely finished can wait until you
/// go looking, and a pill for every finished turn would always be there.
@MainActor
final class AttentionPill: NSView {
    var action: (() -> Void)?

    private let dot = NSView()
    private let label = NSTextField(labelWithString: "")
    private var hovering = false { didSet { paint() } }
    /// Behind the pill, so its words can be mixed to read on it.
    var ground: NSColor = .black { didSet { paint() } }

    private static let height: CGFloat = 20
    private static let maximumWidth: CGFloat = 240
    private static let tint = Activity.blocked.color ?? .systemOrange

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
        wantsLayer = true
        layer?.cornerRadius = Self.height / 2
        layer?.cornerCurve = .continuous
        setAccessibilityElement(true)
        setAccessibilityRole(.button)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = Self.tint.cgColor
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        for view in [dot, label] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            widthAnchor.constraint(lessThanOrEqualToConstant: Self.maximumWidth),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        paint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Nil hides it.
    func show(_ text: String?, detail: String? = nil) {
        isHidden = text == nil
        guard let text else { return }
        if label.stringValue != text { label.stringValue = text }
        toolTip = [text, detail].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityLabel(text)
    }

    private func paint() {
        layer?.backgroundColor = Self.tint.withAlphaComponent(hovering ? 0.28 : 0.18).cgColor
        label.textColor = ground.isDark
            ? Self.tint : Self.tint.blended(withFraction: 0.5, of: .black) ?? Self.tint
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .inVisibleRect, .activeInActiveApp],
            owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    // Taken, so a press here isn't the start of dragging the window.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        action?()
    }
    override func accessibilityPerformPress() -> Bool { action?(); return true }
}
