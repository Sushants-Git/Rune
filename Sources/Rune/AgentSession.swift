import Foundation

/// Works out which agent, if any, is in each terminal.
///
/// *What it is doing* is no longer this file's business: agents say so
/// themselves over OSC 7501, and `ProgramStatus` listens. Rune used to rebuild
/// that from Codex's rollout logs, pi's session logs and opencode's database,
/// each matched to a terminal by working directory, each stale in its own way.
///
/// The one survivor is Claude Code's `~/.claude/sessions/<pid>.json`. It has the
/// session's name, which the protocol doesn't, and it is keyed by process id,
/// so it still answers inside tmux, where the escape sequence never gets out.
///
/// Nothing here reads the terminal, and nothing here runs on the main thread.

/// One terminal, as much as the monitor needs to know about it.
struct AgentProbe: Sendable {
    let surface: UUID
    /// The foreground process. This is the join key: agents publish their state
    /// against their own pid.
    let pid: pid_t
}

/// What the monitor found.
struct AgentVerdict: Sendable {
    let surface: UUID
    let agent: AgentIcon?
    /// A recognised program that isn't an agent — vim, docker, psql. Only ever
    /// a picture for the ⌘K row; nothing here reports state.
    var program: ProgramIcon?
    /// Where the terminal really is, when only tmux could say.
    var directory: String?
    /// Only ever Claude's, from its session file. See `ProgramStatus` for the rest.
    let activity: Activity
    /// Why, when the agent says why — "dialog open" while it holds a prompt.
    let detail: String?
    /// The agent's own name for the session: `rune-4b`, `devfolio-api-a7`.
    let sessionName: String?

    static func none(_ surface: UUID) -> AgentVerdict {
        AgentVerdict(
            surface: surface, agent: nil, activity: .idle, detail: nil, sessionName: nil)
    }
}

/// Polls agent state on a background queue.
///
/// The main thread's entire share of this is collecting one foreground pid per
/// terminal — a `tcgetpgrp`, which takes no libghostty lock.
final class AgentMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.rune.agent-monitor", qos: .utility)

    /// Queue-confined. What tmux says is in each attached client's pane.
    private var tmuxPanes = TmuxPanes()

    /// Look at every probe and hand back what it found. The completion runs on
    /// the main actor.
    func probe(
        _ probes: [AgentProbe],
        completion: @escaping @MainActor @Sendable ([AgentVerdict]) -> Void
    ) {
        queue.async { [self] in
            let verdicts = probes.map(examine)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(verdicts) }
            }
        }
    }

    /// Kept so the controller has something to call when a terminal closes;
    /// there is no per-surface state left to discard, which is the point.
    func forget(_ surface: UUID) {}

    // MARK: - The work, all of it off the main thread

    private func examine(_ probe: AgentProbe) -> AgentVerdict {
        guard probe.pid > 0 else { return .none(probe.surface) }

        // Everything in the foreground group, not just its leader. A shell that
        // could not exec what you asked for stays the leader with the real
        // program beside it — see `ProcessGroup`.
        var candidates = ProcessGroup.members(of: probe.pid)
        if candidates.isEmpty { candidates = [probe.pid] }

        // tmux is the one wrapper the process table cannot see through, so ask
        // it. Whatever is in the pane outranks the client sitting in front of
        // it: nobody wants to be told their terminal is running tmux.
        var paneCommand: String?
        var paneDirectory: String?
        if let client = candidates.first(where: { isTmux($0) }) {
            tmuxPanes.refresh()
            if let pane = tmuxPanes.byClient[client] {
                paneCommand = pane.command
                paneDirectory = pane.directory
                candidates = ProcessGroup.descendants(of: pane.pid) + candidates
            }
        }

        // Claude publishes against its own pid, so a hit is proof of both which
        // agent it is and what it is doing.
        for pid in candidates {
            if let session = ClaudeSessionFile.find(startingAt: pid) {
                return AgentVerdict(
                    surface: probe.surface,
                    agent: .claude,
                    directory: paneDirectory,
                    activity: session.activity,
                    detail: session.detail,
                    sessionName: session.name)
            }
        }

        // The first recognised agent anywhere in the group, then tmux's own
        // word for the pane as a fallback — inside a pane the process tree may
        // not reach the agent, but tmux still names it.
        var agent: AgentIcon?
        for pid in candidates {
            if let found = AgentIcon.detect(arguments: ProcessArguments.of(pid: pid)) {
                agent = found
                break
            }
        }
        if agent == nil, let paneCommand {
            agent = AgentIcon.detect(arguments: [paneCommand])
        }

        guard let agent else {
            // Not an agent, but possibly something worth putting a face on.
            var program: ProgramIcon?
            for pid in candidates {
                if let found = ProgramIcon.detect(arguments: ProcessArguments.of(pid: pid)),
                   found != .tmux || paneCommand == nil {
                    program = found
                    break
                }
            }
            if program == nil, let paneCommand {
                program = ProgramIcon.detect(arguments: [paneCommand]) ?? .tmux
            }
            return AgentVerdict(
                surface: probe.surface, agent: nil, program: program,
                directory: paneDirectory,
                activity: .idle, detail: nil, sessionName: nil)
        }

        // What it is doing, it says for itself.
        return AgentVerdict(
            surface: probe.surface, agent: agent, directory: paneDirectory,
            activity: .idle, detail: nil, sessionName: nil)
    }

    private func isTmux(_ pid: pid_t) -> Bool {
        ProgramIcon.detect(arguments: ProcessArguments.of(pid: pid)) == .tmux
    }
}

// MARK: - Claude Code

/// `~/.claude/sessions/<pid>.json`, which Claude Code keeps current for every
/// live session it owns.
enum ClaudeSessionFile {
    struct State {
        var activity: Activity
        var detail: String?
        var name: String?
    }

    /// Find the session belonging to `pid`, or to whichever ancestor of it owns
    /// one.
    ///
    /// The walk matters because the foreground process isn't always the agent
    /// itself — run something from inside Claude and the pty's foreground group
    /// is the child, whose pid Claude has never heard of. Its parent is.
    static func find(startingAt pid: pid_t, maximumDepth: Int = 4) -> State? {
        var current = pid
        for _ in 0..<maximumDepth {
            // The file existing isn't quite proof on its own. Claude leaves one
            // behind when it exits, and macOS reuses process ids eventually, so
            // a long-lived window could land a plain shell on a dead session's
            // number and inherit its status. Confirming the process really is
            // Claude costs one `sysctl`, on this queue, only for terminals that
            // matched — which is to say, only for real agents.
            if let state = read(pid: current), isClaude(current) { return state }
            guard let parent = parentPID(of: current), parent > 1 else { return nil }
            current = parent
        }
        return nil
    }

    private static func isClaude(_ pid: pid_t) -> Bool {
        AgentIcon.detect(arguments: ProcessArguments.of(pid: pid)) == .claude
    }

    /// Every account's home, not just `~/.claude`: an agent started with
    /// `CLAUDE_CONFIG_DIR=~/.claude-alt` writes its status file there, and
    /// looking only in the default home left those agents with no status at
    /// all. Re-listed at most once a minute — accounts come and go rarely.
    private static let homes = AccountHomes { AgentHistory.Account.claude() }

    private static func read(pid: pid_t) -> State? {
        let data = homes.current.lazy
            .map { $0.home.appendingPathComponent("sessions/\(pid).json") }
            .compactMap { try? Data(contentsOf: $0) }
            .first
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = object["status"] as? String
        else { return nil }

        // Guard against a stale file left by a dead process that a new one has
        // since been given the same pid: the file names its own pid.
        if let recorded = object["pid"] as? Int, pid_t(recorded) != pid { return nil }

        let name = object["name"] as? String
        switch status {
        case "busy":
            return State(activity: .working, detail: nil, name: name)
        case "waiting":
            // Blocked on you rather than merely finished, but that's the same
            // instruction either way, so it reads as "your turn" too. The
            // difference survives in the detail: `waitingFor` says what it's
            // stuck on, "dialog open" while it holds a permission prompt.
            let reason = object["waitingFor"] as? String
            return State(activity: .waiting, detail: reason.map(phrase), name: name)
        case "idle":
            return State(activity: .waiting, detail: nil, name: name)
        default:
            return nil
        }
    }

    /// Claude's reasons are written for a log, not for a row.
    private static func phrase(_ reason: String) -> String {
        switch reason {
        case "dialog open": "answer it"
        case "input": "wants input"
        default: reason
        }
    }

    /// A process's parent, via `sysctl`. Cheap, and this is on the monitor's
    /// own queue regardless.
    private static func parentPID(of pid: pid_t) -> pid_t? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}

// MARK: - Codex

/// Codex's own progress spinner, read back out of the terminal title.
///
/// Codex sets the title to `"⠴ rune_website"` while it is generating and
/// `"rune_website"` the moment it stops, cycling the braille frame a few times
/// a second.
///
/// Matching the block rather than the ten specific frames Codex happens to
/// cycle through: the set is a detail of whichever spinner library it links,
/// and a new frame appearing shouldn't read as "stopped".
enum CodexTitle {
    /// Braille Patterns. Every spinner frame lives in here, and nothing a
    /// terminal would legitimately be *called* does.
    private static let brailleRange: ClosedRange<UInt32> = 0x2800...0x28FF

    static func isWorking(_ title: String) -> Bool {
        guard let first = title.unicodeScalars.first else { return false }
        return brailleRange.contains(first.value)
    }

    /// The title with the spinner frame removed, for anywhere the terminal is
    /// named rather than described.
    ///
    /// Stricter than `isWorking`, and deliberately: that one only ever runs
    /// against a terminal already identified as Codex, while this runs against
    /// every title in the window. Requiring the trailing space Codex always
    /// emits means a program that genuinely opens its title with a braille
    /// character keeps its first letter.
    static func withoutSpinner(_ title: String) -> String {
        guard isWorking(title) else { return title }
        let rest = title.dropFirst()
        guard rest.first == " " else { return title }
        return String(rest.dropFirst())
    }
}

/// A list of an agent's account homes, re-read at most once a minute.
final class AccountHomes: @unchecked Sendable {
    private let lock = NSLock()
    private let load: () -> [AgentHistory.Account]
    private var cached: [AgentHistory.Account] = []
    private var loadedAt = Date.distantPast

    init(_ load: @escaping () -> [AgentHistory.Account]) { self.load = load }

    var current: [AgentHistory.Account] {
        lock.lock()
        defer { lock.unlock() }
        if Date().timeIntervalSince(loadedAt) > 60 {
            cached = load()
            loadedAt = Date()
        }
        return cached
    }
}
