import Foundation

/// What the programs in one terminal say they are doing, over OSC 7501.
/// https://www.superlogical.com/rex/docs/build/program-status
///
/// Claude Code, Codex, opencode and pi all report this way, so the state is
/// stated rather than worked out, it arrives the moment it changes, and it
/// arrives on the terminal it belongs to. libghostty answers the support query
/// and hands over each report as sent; reading and remembering them is here.
struct ProgramStatus {
    /// Loudest first: the order in which a child gets to speak when the program
    /// sends nothing for itself.
    private enum State: String, CaseIterable {
        case blocked, working, error, done, idle

        var rank: Int { Self.allCases.firstIndex(of: self)! }
        /// `done` and `error` are results, and outlive what produced them.
        var isResult: Bool { self == .done || self == .error }
    }

    private struct Record {
        var state: State
        var kind: String?
        var message: String?
        var updated: Int
    }

    /// By id. The program itself is "", and `build/test` is a child of `build`.
    private var records: [String: Record] = [:]
    private var updates = 0
    /// The command behind these records is gone, so what is left is only a
    /// result waiting to be seen.
    private var isLeftover = false

    /// Apply one report. Returns false if it was refused, in which case
    /// nothing in it was applied.
    @discardableResult
    mutating func apply(_ report: String) -> Bool {
        guard let fields = Self.fields(of: report), let state = fields["state"] else { return false }
        let id = fields["id"] ?? ""

        if state == "clear" {
            records = id.isEmpty ? [:] : records.filter { key, _ in
                key != id && !key.hasPrefix(id + "/")
            }
            return true
        }
        guard let state = State(rawValue: state) else { return false }

        var message: String?
        // Checked even though Rune doesn't show it: text that doesn't decode
        // discards the whole report.
        if let title = fields["title"], Self.text(title, limit: 192) == nil { return false }
        if let encoded = fields["msg"] {
            guard let text = Self.text(encoded, limit: 2048) else { return false }
            message = text.isEmpty ? nil : text
        }

        updates += 1
        if records[id] == nil, records.count >= Self.maximumRecords,
           let oldest = records.min(by: { $0.value.updated < $1.value.updated })?.key {
            records[oldest] = nil
        }
        records[id] = Record(
            state: state, kind: state == .blocked ? fields["kind"] : nil,
            message: message, updated: updates)
        isLeftover = false
        return true
    }

    /// The command that was reporting has ended: its shell is back at a prompt,
    /// or its processes are gone. Whatever it said it was doing, it isn't.
    mutating func commandEnded() {
        records = records.filter { $0.value.state.isResult }
        isLeftover = true
    }

    /// You looked. A result left by a finished command has done its job; an
    /// agent still sitting at its prompt is still your turn.
    mutating func acknowledge() {
        if isLeftover { records = [:] }
    }

    /// The one thing worth saying about all of it, or nil if nothing has.
    ///
    /// The root speaks for the program, except that a child stuck on you is
    /// news whatever the root says. A child merely working is not: a dev server
    /// left running in the background would keep an agent "working" for hours
    /// after it had answered.
    var status: Status? {
        let loudest = records.min {
            ($0.value.state.rank, -$0.value.updated) < ($1.value.state.rank, -$1.value.updated)
        }?.value
        let root = records[""]
        guard let record = loudest?.state == .blocked && root?.state != .blocked
            ? loudest : root ?? loudest else { return nil }

        switch record.state {
        case .working:
            return Status(activity: .working, detail: record.message)
        case .idle, .done:
            return Status(activity: .waiting, headline: "your turn", detail: record.message)
        case .error:
            return Status(activity: .waiting, headline: "failed", detail: record.message)
        case .blocked:
            let headline = switch record.kind {
            case "permission": "needs approval"
            case "question": "has a question"
            case "auth": "needs sign-in"
            default: "needs you"
            }
            return Status(activity: .waiting, headline: headline, detail: record.message)
        }
    }

    // MARK: - Reading a report

    private static let maximumRecords = 256
    private static let limits = ["id": 128, "app": 32, "title": 256, "msg": 2732]
    private static let nameBytes = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.+-".utf8)
    private static let valueBytes = nameBytes.union(",/=".utf8)

    /// The report's pairs, or nil if any of it breaks a limit. A malformed pair
    /// is skipped; a malformed id is not, because the report would then fall
    /// back to the root and overwrite it.
    private static func fields(of report: String) -> [String: String]? {
        var fields: [String: String] = [:]
        for pair in report.split(separator: ":") {
            guard let equals = pair.firstIndex(of: "=") else { continue }
            let key = pair[..<equals].trimmingCharacters(in: .whitespaces)
            let value = pair[pair.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard key.utf8.count <= 16, value.utf8.count <= limits[key] ?? .max else { return nil }
            if key == "id", !isIdentifier(value) { return nil }
            guard !key.isEmpty, value.utf8.allSatisfy(valueBytes.contains) else { continue }
            fields[key] = value
        }
        return fields
    }

    private static func isIdentifier(_ id: String) -> Bool {
        let segments = id.split(separator: "/", omittingEmptySubsequences: false)
        return segments.count <= 8 && segments.allSatisfy {
            (1...32).contains($0.utf8.count) && $0.utf8.allSatisfy(nameBytes.contains)
        }
    }

    /// Base64 to one line of text. It comes from whatever is running in the
    /// terminal, so control characters refuse it, and the invisible ones that
    /// reorder the text around them are dropped.
    private static func text(_ encoded: String, limit: Int) -> String? {
        let bare = encoded.replacingOccurrences(of: "=+$", with: "", options: .regularExpression)
        let padded = bare + String(repeating: "=", count: (4 - bare.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), data.count <= limit,
              let text = String(data: data, encoding: .utf8),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        var shown = String.UnicodeScalarView()
        shown.append(contentsOf: text.unicodeScalars.filter { !$0.properties.isBidiControl })
        return String(shown).trimmingCharacters(in: .whitespaces)
    }
}
