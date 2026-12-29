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
        case .working: .systemGreen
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

/// The full readout for the ⌘K list, where the whole point of the row is
/// telling you where to go.
///
/// Two weights. An agent that wants you gets a filled capsule, because that is
/// the row you opened the list to find. One that is busy gets a dot and plain
/// text: it is information, and four capsules in a column would leave nothing
/// standing out.
@MainActor
final class ActivityBadge: NSView {
    init?(_ status: Status) {
        guard let color = status.activity.color, let words = status.words else {
            return nil
        }
        super.init(frame: .zero)

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        if status.activity.pulses { Pulse.apply(to: dot.layer) }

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
        field.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: stopped ? .medium : .regular)
        field.textColor = stopped ? PaletteStyle.legible(color) : PaletteStyle.secondaryText
        field.lineBreakMode = .byClipping
        field.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.translatesAutoresizingMaskIntoConstraints = false
        toolTip = status.detail

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = stopped ? color.withAlphaComponent(0.16).cgColor : nil

        addSubview(dot)
        addSubview(field)
        translatesAutoresizingMaskIntoConstraints = false
        let inset: CGFloat = stopped ? 8 : 0
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),

            field.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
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
