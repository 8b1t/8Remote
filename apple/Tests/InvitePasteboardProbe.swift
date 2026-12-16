import AppKit

// Works only on a uniquely named private pasteboard, never on the general one, and keeps its
// copy records in a temporary folder of its own, never in the Host's record folder.
@main
struct InvitePasteboardProbe {
    static func main() {
        let board = NSPasteboard(name: NSPasteboard.Name("com.eightremote.probe.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("eightremote-invite-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Disposable fixture: a documentation address and no key material.
        let invite = "eightremote://connect?v=1&host=192.0.2.1&port=9&key=fixture-not-a-key"

        // The same two minutes the iPad Host gives its copied invite.
        precondition(HostInvitePasteboard.lifetimeSeconds == 120)

        guard let written = HostInvitePasteboard.write(invite, to: board) else {
            preconditionFailure("the invite was not written")
        }
        precondition(board.changeCount == written)
        precondition(board.string(forType: .string) == invite)
        let types = Set(board.types ?? [])
        precondition(types.contains(HostInvitePasteboard.concealed), "missing the concealed marker")
        precondition(types.contains(HostInvitePasteboard.transient), "missing the transient marker")

        // Something copied since stays on the clipboard.
        board.clearContents()
        precondition(board.setString("copied later", forType: .string))
        precondition(!HostInvitePasteboard.clear(board, ifStill: written))
        precondition(board.string(forType: .string) == "copied later")

        // The invite itself is cleared.
        guard let again = HostInvitePasteboard.write(invite, to: board) else {
            preconditionFailure("the invite was not written again")
        }
        precondition(HostInvitePasteboard.clear(board, ifStill: again))
        precondition(board.string(forType: .string) == nil)
        precondition((board.types ?? []).isEmpty)
        print("Invite pasteboard passed")

        leftovers(board, invite: invite, root: root)
        print("Copied invite records passed")
    }

    /// A Host that ends without its quit path (a crash, a force quit, SIGKILL) cannot clear its copy.
    /// It leaves a record, and the next launch of any Host clears the copy if that Host has ended and
    /// nothing was copied since in the same login session.
    static func leftovers(_ board: NSPasteboard, invite: String, root: URL) {
        typealias Record = HostInvitePasteboard.CopyRecord
        guard let boot = HostInvitePasteboard.bootSession(), let session = HostInvitePasteboard.loginSession(),
              let ownStart = HostInvitePasteboard.processStart(getpid()) else {
            preconditionFailure("this process's start, boot or login session could not be read")
        }
        precondition(UUID(uuidString: boot)?.uuidString == boot, "the boot session is not a canonical UUID")
        // The Host's own folder, which this probe never writes.
        precondition(HostInvitePasteboard.recordDirectory?.path
            .hasSuffix("/Library/Application Support/8Remote/Copied Invites") == true)
        precondition(HostInvitePasteboard.recordLimit == 32)

        func folder(_ name: String) -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func names(_ url: URL) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
        }
        func copy() -> Int {
            guard let count = HostInvitePasteboard.write(invite, to: board) else {
                preconditionFailure("the invite was not written")
            }
            return count
        }
        func stillCopied(_ count: Int) -> Bool {
            board.changeCount == count && board.string(forType: .string) == invite
        }
        func cleared(after count: Int) -> Bool {
            board.changeCount != count && board.string(forType: .string) == nil && (board.types ?? []).isEmpty
        }

        // This process's own record names it exactly.
        guard let own = HostInvitePasteboard.ownRecord(changeCount: 7) else {
            preconditionFailure("no record for this process")
        }
        precondition(own == Record(pid: getpid(), started: ownStart, changeCount: 7, session: session, boot: boot))
        precondition(own.fileName == "\(getpid())-\(ownStart)")

        // A record cannot be saved where no folder can be made, or with no folder at all.
        precondition(!HostInvitePasteboard.saveOwnRecord(changeCount: 7, in: URL(fileURLWithPath: "/dev/null/records")))
        precondition(!HostInvitePasteboard.saveOwnRecord(changeCount: 7, in: nil))

        // The saved record holds nothing of the invite and reads back exactly.
        let running = folder("running")
        let copied = copy()
        precondition(HostInvitePasteboard.saveOwnRecord(changeCount: copied, in: running))
        precondition(names(running) == [own.fileName])
        let text = try! String(contentsOf: running.appendingPathComponent(own.fileName), encoding: .utf8)
        for secret in ["eightremote", "key=", "fixture-not-a-key", "192.0.2.1"] {
            precondition(!text.contains(secret), "the record holds part of the invite")
        }
        precondition(Record(fileName: own.fileName, text: text) == HostInvitePasteboard.ownRecord(changeCount: copied))

        // A Host that still runs clears its own copy: another Host's launch leaves the copy and the
        // record alone. Debug and Release Hosts share the bundle id and so this folder; the record
        // tells them apart by process, not by build.
        precondition(HostInvitePasteboard.clearLeftovers(board, in: running) == [.writerRunning])
        precondition(stillCopied(copied))
        precondition(names(running) == [own.fileName])
        let child = sleeper()
        let childRecord = Record(pid: child.pid, started: child.started, changeCount: copied, session: session, boot: boot)
        precondition(HostInvitePasteboard.save(childRecord, in: running))
        precondition(HostInvitePasteboard.clearLeftovers(board, in: running) == [.writerRunning, .writerRunning])
        precondition(stillCopied(copied))

        // A Host removes only its own record.
        HostInvitePasteboard.removeOwnRecord(in: running)
        precondition(names(running) == [childRecord.fileName])

        // Once that Host has ended, the next launch clears the copy and the record.
        child.end()
        precondition(HostInvitePasteboard.processStart(child.pid) != child.started)
        precondition(HostInvitePasteboard.clearLeftovers(board, in: running) == [.cleared])
        precondition(cleared(after: copied))
        precondition(names(running).isEmpty)
        precondition(HostInvitePasteboard.clearLeftovers(board, in: running).isEmpty)

        // A process that has exited but whose exit was not yet collected has ended too.
        var zombie: pid_t = 0
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        precondition(posix_spawn(&zombie, "/usr/bin/true", nil, nil, &arguments, nil) == 0)
        free(arguments[0])
        var exited = siginfo_t()
        precondition(waitid(P_PID, id_t(zombie), &exited, WEXITED | WNOWAIT) == 0)
        precondition(HostInvitePasteboard.processStart(zombie) == nil, "a process that has exited counts as running")
        var status: Int32 = 0
        precondition(waitpid(zombie, &status, 0) == zombie)

        // A pid in use again by another process is not the Host that wrote the record.
        let reused = folder("reused")
        let count = copy()
        precondition(HostInvitePasteboard.save(
            Record(pid: getpid(), started: ownStart - 1, changeCount: count, session: session, boot: boot), in: reused))
        precondition(HostInvitePasteboard.clearLeftovers(board, in: reused) == [.cleared])
        precondition(cleared(after: count))
        precondition(names(reused).isEmpty)

        // Something copied since stays; the record goes.
        let ended = sleeper()
        ended.end()
        let since = folder("since")
        let older = copy()
        precondition(HostInvitePasteboard.save(
            Record(pid: ended.pid, started: ended.started, changeCount: older, session: session, boot: boot), in: since))
        board.clearContents()
        precondition(board.setString("copied later", forType: .string))
        let later = board.changeCount
        precondition(HostInvitePasteboard.clearLeftovers(board, in: since) == [.copiedSince])
        precondition(board.changeCount == later && board.string(forType: .string) == "copied later")
        precondition(names(since).isEmpty)

        // A change count from another boot or another login session belongs to another pasteboard:
        // equal numbers there say nothing, so the copy stays and the record goes.
        for (name, record) in [
            ("boot", Record(pid: ended.pid, started: ended.started, changeCount: 0, session: session,
                            boot: UUID().uuidString)),
            ("session", Record(pid: ended.pid, started: ended.started, changeCount: 0, session: session &+ 1,
                               boot: boot)),
        ] {
            let other = folder(name)
            let count = copy()
            var stale = record
            stale.changeCount = count
            precondition(HostInvitePasteboard.save(stale, in: other))
            precondition(HostInvitePasteboard.clearLeftovers(board, in: other) == [.otherSession], name)
            precondition(stillCopied(count), name)
            precondition(names(other).isEmpty, name)
            precondition(HostInvitePasteboard.clear(board, ifStill: count))
        }

        // Records are read strictly: anything but the exact form is removed and never acted on. Each
        // variant below names the copy now on the pasteboard, so a variant read as a record would clear it.
        let variants: [(Record) -> (String, String)] = [
            { ($0.fileName, "garbage\n") },
            { ($0.fileName, String($0.text.dropLast())) },
            { ($0.fileName, $0.text + "\n") },
            { ($0.fileName, $0.text.replacingOccurrences(of: "v1 ", with: "v2 ")) },
            { ($0.fileName, $0.text.replacingOccurrences(of: " pid=", with: "  pid=")) },
            { ($0.fileName, $0.text.replacingOccurrences(of: "pid=\($0.pid)", with: "pid=+\($0.pid)")) },
            { ($0.fileName, $0.text.replacingOccurrences(of: "count=\($0.changeCount)", with: "count=-\($0.changeCount)")) },
            { ($0.fileName, $0.text.replacingOccurrences(of: "count=\($0.changeCount)", with: "count=0\($0.changeCount)")) },
            { ($0.fileName, $0.text.replacingOccurrences(of: $0.boot, with: $0.boot.lowercased())) },
            { ($0.fileName, $0.text.replacingOccurrences(of: " session=", with: " login=")) },
            { ("1-\($0.started)", $0.text) },
            { ($0.fileName, $0.text + String(repeating: " ", count: 300)) },
        ]
        for (index, variant) in variants.enumerated() {
            let bad = folder("malformed-\(index)")
            let count = copy()
            let good = Record(pid: ended.pid, started: ended.started, changeCount: count, session: session, boot: boot)
            precondition(Record(fileName: good.fileName, text: good.text) == good)
            let (fileName, body) = variant(good)
            precondition(Record(fileName: fileName, text: body) == nil, "accepted malformed record \(index)")
            try! body.write(to: bad.appendingPathComponent(fileName), atomically: true, encoding: .utf8)
            precondition(HostInvitePasteboard.clearLeftovers(board, in: bad) == [.malformed], "record \(index)")
            precondition(stillCopied(count), "record \(index)")
            precondition(names(bad).isEmpty, "record \(index)")
            precondition(HostInvitePasteboard.clear(board, ifStill: count))
        }
        let good = Record(pid: ended.pid, started: ended.started, changeCount: 0, session: session, boot: boot)

        // Only names in the record form are looked at. A folder in that form stays; a link in that form
        // is removed without its target being read or removed.
        let mixed = folder("mixed")
        let target = root.appendingPathComponent("target")
        try! good.text.write(to: target, atomically: true, encoding: .utf8)
        try! "x".write(to: mixed.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try! FileManager.default.createDirectory(at: mixed.appendingPathComponent("2-3"), withIntermediateDirectories: true)
        try! FileManager.default.createSymbolicLink(at: mixed.appendingPathComponent(good.fileName), withDestinationURL: target)
        precondition(HostInvitePasteboard.clearLeftovers(board, in: mixed) == [.malformed, .malformed])
        precondition(names(mixed) == ["2-3", "notes.txt"])
        precondition(try! String(contentsOf: target, encoding: .utf8) == good.text)

        // At most recordLimit records are looked at in one launch.
        let many = folder("many")
        for index in 1...40 {
            try! "garbage\n".write(to: many.appendingPathComponent("\(index)-1"), atomically: true, encoding: .utf8)
        }
        precondition(HostInvitePasteboard.clearLeftovers(board, in: many).count == 32)
        precondition(names(many).count == 8)
        precondition(HostInvitePasteboard.clearLeftovers(board, in: many).count == 8)
        precondition(names(many).isEmpty)

        // No folder, no records.
        precondition(HostInvitePasteboard.clearLeftovers(board, in: root.appendingPathComponent("absent")).isEmpty)
        precondition(HostInvitePasteboard.clearLeftovers(board, in: nil).isEmpty)
    }

    /// A child process of this probe, to stand for another Host: running, then ended.
    struct Sleeper {
        let process: Process
        let pid: Int32
        let started: Int64
        func end() {
            process.terminate()
            process.waitUntilExit()
        }
    }

    static func sleeper() -> Sleeper {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try! process.run()
        let pid = process.processIdentifier
        guard let started = HostInvitePasteboard.processStart(pid) else {
            preconditionFailure("the child's start could not be read")
        }
        return Sleeper(process: process, pid: pid, started: started)
    }
}
