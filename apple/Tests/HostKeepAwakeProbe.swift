import AppKit
import Foundation

@main
struct HostKeepAwakeProbe {
    final class MockToken: NSObject {
        let id: Int
        init(_ id: Int) { self.id = id }
    }

    static func pmsetAssertionLines() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "assertions"]
        let pipe = Pipe()
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            preconditionFailure("Failed to run pmset: \(error)")
        }
        process.waitUntilExit()
        precondition(process.terminationStatus == 0, "pmset exited with \(process.terminationStatus)")
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let pidPrefix = "pid \(getpid())("
        return output.split(separator: "\n")
            .map(String.init)
            .filter { $0.contains(pidPrefix) && $0.contains(HostKeepAwake.reason) }
    }

    static func assertRealAssertion(active: Bool, context: String) {
        let lines = pmsetAssertionLines()
        if active {
            precondition(
                lines.contains { $0.contains("PreventUserIdleSystemSleep") },
                "\(context): missing PreventUserIdleSystemSleep assertion for pid \(getpid()); lines=\(lines)"
            )
            precondition(
                lines.contains { $0.contains("PreventUserIdleDisplaySleep") },
                "\(context): missing PreventUserIdleDisplaySleep assertion for pid \(getpid()); lines=\(lines)"
            )
        } else {
            precondition(
                lines.isEmpty,
                "\(context): expected no keep-awake assertions for pid \(getpid()), found \(lines)"
            )
        }
    }

    static func testMockLifecycle() {
        var begun: [(ProcessInfo.ActivityOptions, String, MockToken)] = []
        var ended: [MockToken] = []
        var nextID = 1

        let makeKeepAwake = {
            HostKeepAwake(
                begin: { options, reason in
                    let token = MockToken(nextID)
                    nextID += 1
                    begun.append((options, reason, token))
                    return token
                },
                end: { token in
                    guard let mock = token as? MockToken else {
                        preconditionFailure("Unexpected token type")
                    }
                    ended.append(mock)
                }
            )
        }

        do {
            let awake = makeKeepAwake()
            precondition(!awake.isActive)
            precondition(begun.isEmpty && ended.isEmpty)

            awake.setActive(false)
            precondition(!awake.isActive && begun.isEmpty && ended.isEmpty)

            awake.setActive(true)
            precondition(awake.isActive)
            precondition(begun.count == 1 && ended.isEmpty)
            precondition(begun[0].0 == [.userInitiated, .idleDisplaySleepDisabled])
            precondition(begun[0].1 == HostKeepAwake.reason)

            // Duplicate enable is a no-op.
            awake.setActive(true)
            precondition(awake.isActive && begun.count == 1 && ended.isEmpty)

            awake.setActive(false)
            precondition(!awake.isActive)
            precondition(ended.count == 1 && ended[0] === begun[0].2)

            // Duplicate disable is a no-op.
            awake.setActive(false)
            precondition(!awake.isActive && ended.count == 1)

            // Second activation cycle works cleanly.
            awake.setActive(true)
            precondition(awake.isActive && begun.count == 2 && ended.count == 1)
            awake.setActive(false)
            precondition(!awake.isActive && ended.count == 2 && ended[1] === begun[1].2)

            // Dropping while active releases in deinit.
            awake.setActive(true)
            precondition(awake.isActive && begun.count == 3 && ended.count == 2)
        }
        precondition(ended.count == 3 && ended[2] === begun[2].2, "deinit did not end active assertion")
    }

    static func testRealAssertion() {
        let awake = HostKeepAwake()
        assertRealAssertion(active: false, context: "initial")

        awake.setActive(true)
        precondition(awake.isActive)
        assertRealAssertion(active: true, context: "HostKeepAwake enabled")

        awake.setActive(false)
        precondition(!awake.isActive)
        assertRealAssertion(active: false, context: "HostKeepAwake disabled")
    }

    @MainActor
    static func testHostSession() {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: "keepAwake")
        defer {
            if let original {
                defaults.set(original, forKey: "keepAwake")
            } else {
                defaults.removeObject(forKey: "keepAwake")
            }
        }

        defaults.removeObject(forKey: "keepAwake")
        let fresh = HostSession()
        precondition(!fresh.keepAwake, "keepAwake must default to false")
        precondition(!fresh.isKeepingAwake, "assertion must be inactive when sharing is off")

        fresh.setKeepAwake(true)
        precondition(fresh.keepAwake)
        precondition(defaults.bool(forKey: "keepAwake"))
        precondition(!fresh.isKeepingAwake, "assertion must stay inactive while sharing is off")
        assertRealAssertion(active: false, context: "preference enabled while idle")

        let persisted = HostSession()
        precondition(persisted.keepAwake, "fresh HostSession did not load persisted keepAwake")
        precondition(!persisted.isKeepingAwake)

        guard persisted.canCapture else {
            print("NOTE not exercised: HostSession.start() keep-awake transitions skipped because this process has no Screen Recording permission")
            return
        }

        persisted.useRelay = true
        persisted.relayAddress = "192.0.2.1"
        persisted.relayPort = "9"
        defer { if persisted.sharing { persisted.stop(reason: "probe: stopped") } }

        persisted.start()
        precondition(persisted.sharing, "in-memory relay start did not begin: \(persisted.state)")
        precondition(persisted.isKeepingAwake, "assertion did not activate on start()")
        assertRealAssertion(active: true, context: "sharing started with keepAwake on")

        persisted.setKeepAwake(false)
        precondition(persisted.sharing, "toggling keepAwake off must not stop sharing")
        precondition(!persisted.keepAwake)
        precondition(!persisted.isKeepingAwake)
        assertRealAssertion(active: false, context: "keepAwake toggled off while sharing")

        persisted.setKeepAwake(true)
        precondition(persisted.keepAwake && persisted.isKeepingAwake)
        assertRealAssertion(active: true, context: "keepAwake toggled on while sharing")

        persisted.stop()
        precondition(!persisted.sharing && persisted.keepAwake && !persisted.isKeepingAwake)
        assertRealAssertion(active: false, context: "sharing stopped")

        persisted.start()
        precondition(persisted.sharing && persisted.isKeepingAwake)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        precondition(!persisted.sharing && !persisted.isKeepingAwake)
        assertRealAssertion(active: false, context: "display sleep stopped sharing")

        persisted.start()
        precondition(persisted.sharing && persisted.isKeepingAwake)
        persisted.beginQuitDrain()
        precondition(persisted.isQuitting && !persisted.sharing && !persisted.isKeepingAwake)
        persisted.setKeepAwake(false)
        persisted.setKeepAwake(true)
        precondition(!persisted.isKeepingAwake, "assertion must remain inactive while quitting")
        assertRealAssertion(active: false, context: "quitting")
    }

    @MainActor
    static func main() {
        for name in ProcessInfo.processInfo.environment.keys where name.hasPrefix("EIGHTREMOTE_") {
            unsetenv(name)
        }
        testMockLifecycle()
        testRealAssertion()
        testHostSession()
        print("PASS host keep-awake probe")
    }
}
