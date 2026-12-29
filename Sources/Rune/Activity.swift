import Cocoa

/// What a terminal is doing right now, as far as Rune can tell from outside it.
///
/// The point is triage. With several agents running, the question you're
/// actually asking is "which one is waiting on me" — so the ⌘K list and the tab
/// strip say so in words, rather than making you visit each one to find out.
///
/// Ordering is by how much it wants you, because a workspace reports the
/// loudest thing any of its terminals is doing. An agent that's busy needs
/// nothing; one that finished can wait until you're ready; one that is stuck
/// on a question has stopped in the middle and stays stopped until you go.
///
/// There is deliberately no "a command is running" state either.
///
/// Rune used to have one, inferred from how recently libghostty asked for a
/// frame. That was never a measure of output: the renderer also asks for a
/// frame every time the cursor blinks, which is every 600ms, forever. So every
/// focused terminal claimed to be running something for as long as it was open.
/// Knowing a plain command is running needs shell integration (OSC 133), not a
/// guess — until then Rune says nothing about it, which at least is true.
enum Activity: Comparable {
    /// Nothing worth saying: a shell, or an agent that doesn't publish state.
    case idle
    /// An agent is mid-turn.
    case working
    /// It finished. Your turn, whenever you like.
    case waiting
    /// It stopped on an error.
    case failed
    /// It is stuck on you: a permission, a question, a sign-in.
    case blocked

    /// The colour of the indicator. Nil means "say nothing at all", which is
    /// the right answer for a terminal Rune knows nothing about.
    var color: NSColor? {
        switch self {
        case .idle: nil
        case .working: .systemGray
        case .waiting: .systemBlue
        case .failed: .systemRed
        case .blocked: .systemOrange
        }
    }

    /// The word Rune actually shows. A coloured dot on its own is a riddle;
    /// this is the answer to it.
    var label: String? {
        switch self {
        case .idle: nil
        case .working: "working"
        case .waiting: "your turn"
        case .failed: "failed"
        case .blocked: "needs you"
        }
    }

    /// Whether the indicator should pulse. Only for the state that is actually
    /// in motion — a steady dot for a steady state.
    var pulses: Bool { self == .working }

    /// Whether the agent has stopped, for whatever reason.
    var hasStopped: Bool { self >= .waiting }
}

/// An activity plus whatever the agent said about it, and when it started.
///
/// Both words come from the program itself. See `ProgramStatus`.
///
/// Deliberately not `Equatable`: the two questions Rune asks of a pair of
/// statuses are "which of these is louder" and "is this worth a redraw", and
/// they have different answers. Conflating them into `==` invites the wrong one.
struct Status {
    var activity: Activity = .idle
    /// What to call this state when the activity's own label is too vague:
    /// "needs approval" rather than "needs you".
    var headline: String?
    /// What the program said about it, in its own words and at any length.
    var detail: String?
    /// When this terminal entered this activity, for the elapsed-time readout.
    var since: Date = Date()

    /// The state in words, or nil when there is nothing to say.
    var words: String? { headline ?? activity.label }

    /// The loudest of a set — what a tab or workspace reports on behalf of the
    /// terminals inside it.
    static func loudest(of statuses: [Status]) -> Status {
        statuses.max { $0.activity < $1.activity } ?? Status()
    }

    /// Whether a change is worth redrawing chrome for. `since` deliberately
    /// isn't compared — it moves on its own and would force a redraw a second.
    func differs(from other: Status) -> Bool {
        activity != other.activity || headline != other.headline || detail != other.detail
    }

    /// `working · 1m 20s` — the elapsed part, or nil for states where how long
    /// it's been says nothing useful. Only `working` gets one: for "your turn"
    /// the clock stopped being information the moment it became your move.
    func elapsedText(now: Date = Date()) -> String? {
        guard activity == .working else { return nil }
        let seconds = Int(now.timeIntervalSince(since))
        guard seconds >= 3 else { return nil }
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return seconds % 60 == 0 ? "\(minutes)m" : "\(minutes)m \(seconds % 60)s" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }
}

/// The breathing an in-motion indicator does.
///
/// A slow breath rather than a blink: it has to be noticeable in the corner of
/// your eye while you're reading something else, and ignorable the rest of the
/// time. A blink is neither.
enum Pulse {
    private static let key = "pulse"

    static func apply(to layer: CALayer?) {
        // Re-adding would restart the cycle, and this is called on every
        // refresh of a terminal that is still doing the same thing.
        guard let layer, layer.animation(forKey: key) == nil else { return }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 1.0
        animation.toValue = 0.35
        animation.duration = 0.9
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: key)
    }

    static func remove(from layer: CALayer?) {
        layer?.removeAnimation(forKey: key)
    }
}

/// Three dots bubbling, for an agent at work.
///
/// Motion is what says "busy", so it needs no colour, and colour is left to the
/// agents that have stopped.
final class BubblingDots: NSView {
    private static let side: CGFloat = 4
    private static let gap: CGFloat = 3
    private static let period: CFTimeInterval = 1.2
    static let width = side * 3 + gap * 2

    private let dots = (0..<3).map { _ in CALayer() }

    var color: NSColor = .systemGray {
        didSet { dots.forEach { $0.backgroundColor = color.cgColor } }
    }

    init(color: NSColor = .systemGray) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        for (index, dot) in dots.enumerated() {
            dot.frame = CGRect(
                x: CGFloat(index) * (Self.side + Self.gap), y: 3, width: Self.side, height: Self.side)
            dot.cornerRadius = Self.side / 2
            dot.opacity = 0.35 + 0.3 * Float(index)
            layer?.addSublayer(dot)
        }
        self.color = color
        // `didSet` doesn't run from an initialiser.
        dots.forEach { $0.backgroundColor = color.cgColor }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            heightAnchor.constraint(equalToConstant: 10),
        ])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Core Animation drops a layer's animations when it leaves a window.
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for (index, dot) in dots.enumerated() {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.3, 1, 0.3, 0.3]
            let rise = CAKeyframeAnimation(keyPath: "transform.translation.y")
            rise.values = [0, 2, 0, 0]
            for wave in [fade, rise] {
                wave.keyTimes = [0, 0.25, 0.5, 1]
                wave.timingFunctions = Array(
                    repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 3)
            }
            let bubble = CAAnimationGroup()
            bubble.animations = [fade, rise]
            bubble.duration = Self.period
            bubble.repeatCount = .infinity
            // A fixed moment rather than now. Rows are rebuilt every second,
            // and this keeps the wave in step through it, and every row with
            // every other.
            bubble.beginTime = 1 + Double(index) * 0.16
            dot.add(bubble, forKey: "bubble")
        }
    }
}

/// The full readout for the ⌘K list, where the whole point of the row is
/// telling you where to go.
///
/// One shape for every state: words, then a mark at the row's edge, so the
/// marks make a column you can run your eye down. The dots bubble while an
/// agent works; one that has stopped has a single still dot, and its colour.
@MainActor
final class ActivityBadge: NSView {
    init?(_ status: Status) {
        guard let color = status.activity.color, let words = status.words else {
            return nil
        }
        super.init(frame: .zero)

        // While it works, the agent's own word wins over Rune's generic one —
        // "Running bash" tells you more than "working" ever could. But only
        // when it's short: a sentence in a badge truncates to nonsense. Once it
        // has stopped, what it said is on the row itself.
        var text = words
        if status.activity == .working, let detail = status.detail, detail.count <= Self.maximumDetail {
            text = detail
        }
        text = text.prefix(1).uppercased() + text.dropFirst()
        if let elapsed = status.elapsedText() { text += " · \(elapsed)" }

        let stopped = status.activity.hasStopped
        let field = NSTextField(labelWithString: text)
        // Monospaced digits, or the clock shuffles the row once a second.
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: stopped ? .medium : .regular)
        field.textColor = stopped ? PaletteStyle.legible(color) : PaletteStyle.secondaryText
        field.lineBreakMode = .byClipping
        field.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.translatesAutoresizingMaskIntoConstraints = false
        toolTip = status.detail

        let mark: NSView
        if stopped {
            mark = NSView()
            mark.wantsLayer = true
            mark.layer?.cornerRadius = 3.5
            mark.layer?.backgroundColor = color.cgColor
            mark.translatesAutoresizingMaskIntoConstraints = false
            mark.widthAnchor.constraint(equalToConstant: 7).isActive = true
            mark.heightAnchor.constraint(equalToConstant: 7).isActive = true
        } else {
            mark = BubblingDots(color: PaletteStyle.secondaryText)
        }

        addSubview(field)
        addSubview(mark)
        translatesAutoresizingMaskIntoConstraints = false
        // Both marks are centred on one line, whatever their widths, and the
        // words all end at the same place.
        let slot = BubblingDots.width
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(slot + 8)),
            mark.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -slot / 2),
            mark.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 20),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    /// Anything longer than this is a sentence, not a status.
    private static let maximumDetail = 22

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}
