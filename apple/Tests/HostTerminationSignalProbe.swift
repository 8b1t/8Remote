import AppKit

// Runs HostTerminationSignal in child processes of this probe and sends SIGTERM to those children
// only. A child's quit path clears an invite copy on a uniquely named pasteboard, never the general
// one. The children are applications that may not show a window or a Dock icon, and nothing posts input.
@main
struct HostTerminationSignalProbe {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1].hasPrefix("child-") {
            Child.run(mode: arguments[1], board: arguments[2])
        }
        // Below the eight seconds the capture probe runner waits before it sends SIGKILL.
        precondition(HostTerminationSignal.fallbackSeconds == 5)

        let board = NSPasteboard(name: NSPasteboard.Name("com.eightremote.probe.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        // SIGTERM takes the ordinary quit path: the delegate is asked, answers later as the Host's
        // drain does, the copy on the pasteboard is cleared and the process exits normally.
        let quit = Child.launch("child-quit", board: board)
        quit.waitFor("ready")
        guard board.string(forType: .string) == Child.invite else {
            preconditionFailure("the child did not copy its invite")
        }
        quit.signal()
        let quitEnd = quit.waitForExit(seconds: 5)
        precondition(quitEnd.reason == .exit && quitEnd.status == 0,
                     "SIGTERM did not end the child through its quit path: \(quitEnd)")
        precondition(quit.lines == ["ready", "should-terminate", "will-terminate"], "\(quit.lines)")
        precondition(board.string(forType: .string) == nil && (board.types ?? []).isEmpty,
                     "the quit path left the invite copy")

        // A quit that never ends: SIGTERM still ends the process, at the fallback.
        let stuck = Child.launch("child-stuck", board: board)
        stuck.waitFor("ready")
        stuck.signal()
        let stuckEnd = stuck.waitForExit(seconds: 5)
        precondition(stuckEnd.reason == .uncaughtSignal && stuckEnd.status == SIGTERM, "\(stuckEnd)")
        precondition(stuckEnd.seconds >= 0.9 && stuckEnd.seconds < 3, "the fallback took \(stuckEnd.seconds) s")
        precondition(stuck.lines == ["ready", "quit-called"], "\(stuck.lines)")

        // A main thread that does not run: the quit is never asked for, and the fallback ends the process.
        let hung = Child.launch("child-hung", board: board)
        hung.waitFor("ready")
        hung.signal()
        let hungEnd = hung.waitForExit(seconds: 5)
        precondition(hungEnd.reason == .uncaughtSignal && hungEnd.status == SIGTERM, "\(hungEnd)")
        precondition(hungEnd.seconds >= 0.9 && hungEnd.seconds < 3, "the fallback took \(hungEnd.seconds) s")
        precondition(hung.lines == ["ready"], "\(hung.lines)")

        // A second SIGTERM ends the process at once, long before its fallback.
        let twice = Child.launch("child-twice", board: board)
        twice.waitFor("ready")
        twice.signal()
        twice.waitFor("quit-called")
        twice.signal()
        let twiceEnd = twice.waitForExit(seconds: 5)
        precondition(twiceEnd.reason == .uncaughtSignal && twiceEnd.status == SIGTERM, "\(twiceEnd)")
        precondition(twiceEnd.seconds < 1, "the second SIGTERM took \(twiceEnd.seconds) s")
        print("Host termination signal passed")
    }
}

/// A child process of this probe and what it printed, one line per event.
final class Child: @unchecked Sendable {
    static let invite = "eightremote://connect?v=1&host=192.0.2.1&port=9&key=fixture-not-a-key"

    struct End: CustomStringConvertible {
        let reason: Process.TerminationReason
        let status: Int32
        let seconds: Double
        var description: String { "reason \(reason.rawValue), status \(status), after \(seconds) s" }
    }

    private let process = Process()
    private let lock = NSLock()
    private var text = ""
    private var signalled: ContinuousClock.Instant?

    var lines: [String] {
        lock.withLock { text.split(separator: "\n").map(String.init) }
    }

    static func launch(_ mode: String, board: NSPasteboard) -> Child {
        let child = Child()
        let output = Pipe()
        child.process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.process.arguments = [mode, board.name.rawValue]
        child.process.standardOutput = output
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            child.lock.withLock { child.text += String(decoding: data, as: UTF8.self) }
        }
        try! child.process.run()
        return child
    }

    func waitFor(_ line: String, seconds: Double = 15) {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while !lines.contains(line) {
            guard ContinuousClock.now < deadline, process.isRunning else {
                preconditionFailure("the child never printed \(line): \(lines)")
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    func signal() {
        signalled = .now
        precondition(kill(process.processIdentifier, SIGTERM) == 0)
    }

    func waitForExit(seconds: Double) -> End {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while process.isRunning {
            guard ContinuousClock.now < deadline else {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                preconditionFailure("the child was still running \(seconds) s after SIGTERM: \(lines)")
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        let elapsed = signalled.map { ContinuousClock.now - $0 } ?? .zero
        // Let the last output arrive.
        Thread.sleep(forTimeInterval: 0.05)
        let parts = elapsed.components
        return End(reason: process.terminationReason, status: process.terminationStatus,
                   seconds: Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }

    static func say(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func run(mode: String, board: String) -> Never {
        let delegate = Delegate(mode: mode, board: NSPasteboard(name: NSPasteboard.Name(board)))
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        application.delegate = delegate
        application.run()
        exit(0)
    }

    final class Delegate: NSObject, NSApplicationDelegate {
        let mode: String
        let board: NSPasteboard
        var written = 0
        var source: DispatchSourceSignal?

        init(mode: String, board: NSPasteboard) {
            self.mode = mode
            self.board = board
        }

        func applicationDidFinishLaunching(_ notification: Notification) {
            switch mode {
            case "child-quit":
                guard let count = HostInvitePasteboard.write(Child.invite, to: board) else { exit(3) }
                written = count
                source = HostTerminationSignal.install { NSApp.terminate(nil) }
                Child.say("ready")
            case "child-stuck":
                source = HostTerminationSignal.install(fallbackSeconds: 1) { Child.say("quit-called") }
                Child.say("ready")
            case "child-hung":
                source = HostTerminationSignal.install(fallbackSeconds: 1) { Child.say("quit-called") }
                Child.say("ready")
                Thread.sleep(forTimeInterval: 30)
                exit(4)
            case "child-twice":
                source = HostTerminationSignal.install(fallbackSeconds: 30) { Child.say("quit-called") }
                Child.say("ready")
            default:
                exit(2)
            }
        }

        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            Child.say("should-terminate")
            HostInvitePasteboard.clear(board, ifStill: written)
            // As the Host's drain does: answer a little later, from a timer that also runs in the mode
            // AppKit waits in for the answer (the main queue does not run there).
            let timer = Timer(timeInterval: 0.1, repeats: false) { _ in
                sender.reply(toApplicationShouldTerminate: true)
            }
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .modalPanel)
            return .terminateLater
        }

        func applicationWillTerminate(_ notification: Notification) {
            Child.say("will-terminate")
        }
    }
}
