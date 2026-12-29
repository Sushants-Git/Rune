// The rules of OSC 7501, as Rune applies them. No agents, network or UI.
// swiftc -swift-version 6 Sources/Rune/{ProgramStatus,Activity}.swift scripts/check-program-status.swift -o /tmp/check-program-status
// /tmp/check-program-status
import Cocoa

/// The one thing Activity.swift wants from the rest of the app.
enum PaletteStyle {
    static func font(ofSize size: CGFloat) -> NSFont { .systemFont(ofSize: size) }
}

@main
struct CheckProgramStatus {
    static func main() {
        func base64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
        func after(_ reports: String...) -> ProgramStatus {
            var status = ProgramStatus()
            for report in reports { status.apply(report) }
            return status
        }
        func expect(
            _ status: ProgramStatus, _ activity: Activity?, _ headline: String? = nil,
            _ detail: String? = nil, line: UInt = #line
        ) {
            let got = status.status
            precondition(
                got?.activity == activity && got?.headline == headline && got?.detail == detail,
                "got \(String(describing: got))", line: line)
        }

        // Sequences recorded from the real agents.
        expect(after("state=idle:app=codex"), .waiting, "your turn")
        expect(after("state=idle:app=codex", "state=working:app=codex"), .working)
        expect(after("state=working:app=codex", "state=done:app=codex"), .waiting, "your turn")
        expect(after("state=blocked:app=claude-code:kind=permission:msg=\(base64("trust this folder"))"),
               .waiting, "needs approval", "trust this folder")
        expect(after("state=blocked:app=claude-code", "state=clear"), nil)
        expect(after("state=error:app=pi:msg=\(base64("no such model"))"), .waiting, "failed", "no such model")
        expect(after("state=blocked:kind=question"), .waiting, "has a question")
        expect(after("state=blocked:kind=auth"), .waiting, "needs sign-in")
        expect(after("state=blocked:kind=later"), .waiting, "needs you")

        // A report replaces its record whole.
        expect(after("state=working:msg=\(base64("Building"))"), .working, nil, "Building")
        expect(after("state=working:msg=\(base64("Building"))", "state=working"), .working)

        // Children: one stuck on you is news, one working is not.
        expect(after("state=idle", "state=blocked:id=a:kind=permission"), .waiting, "needs approval")
        expect(after("state=done", "state=working:id=server"), .waiting, "your turn")
        expect(after("state=working:id=a", "state=done:id=b"), .working)
        expect(after("state=blocked:id=a/b", "state=blocked:id=ab", "state=clear:id=a", "state=clear:id=ab"), nil)
        expect(after("state=blocked:id=ab", "state=clear:id=a"), .waiting, "needs you")

        // Refused whole, leaving what was there.
        let long = String(repeating: "a", count: 2733)
        for refused in [
            "", "?", "app=codex", "state=paused", "state=clear:id=a//b", "state=idle:id=", "state=clear:id=a;b",
            "state=idle:id=a/b/c/d/e/f/g/h/i", "state=idle:msg=a", "state=idle:msg=\(long)",
            "state=idle:msg=\(base64("two\nlines"))", "state=idle:title=\(base64("\u{1b}[31m"))",
            "state=idle:\(String(repeating: "k", count: 17))=1",
        ] {
            var status = after("state=working")
            precondition(!status.apply(refused), "should refuse \(refused.prefix(40))")
            expect(status, .working)
        }

        // Forgiven: unknown keys, malformed pairs, repeats, missing padding, spaces.
        expect(after("future=yes:oops:=x:state=idle: state = working :app=b@d"), .working)
        expect(after("state=working:msg=\(base64("ab").replacingOccurrences(of: "=", with: ""))"), .working, nil, "ab")
        expect(after("state=working:msg=\(base64("safe\u{202E}txt"))"), .working, nil, "safetxt")

        // Lifetimes. Work ends with its command; a result waits to be seen.
        var status = after("state=working", "state=blocked:id=a")
        status.commandEnded()
        expect(status, nil)
        status = after("state=done")
        status.acknowledge()
        expect(status, .waiting, "your turn")
        status.commandEnded()
        expect(status, .waiting, "your turn")
        status.acknowledge()
        expect(status, nil)
        status = after("state=done")
        status.commandEnded()
        status.apply("state=idle")
        status.acknowledge()
        expect(status, .waiting, "your turn")

        // Bounded: the least recently updated goes first.
        status = after("state=blocked:id=first")
        for index in 0..<256 { status.apply("state=working:id=n\(index)") }
        expect(status, .working)

        print("Program status checks passed")
    }
}
