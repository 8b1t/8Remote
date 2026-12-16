import AppKit
import Combine
import OSLog

/// The Host session itself in this process. Does it stop when macOS announces display sleep, system sleep,
/// a session change or a locked screen; does it refuse a start while its reading of the screen holds; and
/// does its once-a-second check stop it then?
///
/// Notifications are posted only on this process's own copy of NSWorkspace's centre and reach nothing
/// outside it. The lock's distributed name is never posted: it is handed to the session's own watch.
/// Where the process has Screen Recording permission the probe also starts a session in memory. Only the
/// part of start() that runs at once is reached: the start-up task, which alone opens a listener, a
/// capture or the Keychain, needs the main actor, and this probe never yields it while a session is
/// started. Every such session is stopped before it is judged. Only a relay session and a plain direct
/// session are ever started; a session with a saved connection is only ever refused, because its start-up
/// task would ask the Keychain for the Host's identity before it looks at whether it was cancelled.
@main
struct SystemStopWiringProbe {
    typealias Event = HostSystemStopEvent

    /// Counts what a stop assigns. On a session that was never started a stop changes no value, so the
    /// assignments themselves show that stop(reason:) and the teardown of a connection were entered. They
    /// do not show that a running session was torn down.
    @MainActor
    final class Counter {
        private(set) var sharing = 0, invite = 0, control = 0, state = 0, teardown = 0
        private(set) var offMain = 0
        private var subscriptions: Set<AnyCancellable> = []

        init(_ session: HostSession) {
            session.$sharing.dropFirst().sink { [unowned self] _ in sharing += 1; note() }.store(in: &subscriptions)
            session.$invite.dropFirst().sink { [unowned self] _ in invite += 1; note() }.store(in: &subscriptions)
            session.$controlEnabled.dropFirst().sink { [unowned self] _ in control += 1; note() }.store(in: &subscriptions)
            session.$state.dropFirst().sink { [unowned self] _ in state += 1; note() }.store(in: &subscriptions)
            // The teardown of a connection republishes this number each time it runs.
            session.presentationMetrics.$executedInputs.dropFirst().sink { [unowned self] _ in teardown += 1; note() }
                .store(in: &subscriptions)
        }

        private func note() { if !Thread.isMainThread { offMain += 1 } }
        var stops: [Int] { [sharing, invite, control, state, teardown] }
    }

    /// Every one of the five assignments was made again: the whole stop ran.
    static func wholeStop(from before: [Int], to after: [Int]) -> Bool {
        zip(before, after).allSatisfy { $0.1 > $0.0 }
    }

    static let counted = "counted as assignments of sharing, invite, remote input, the line shown and the teardown"

    @MainActor
    static func main() {
        // The session reads the Host's launch switches from the environment. None may reach it, also when
        // the built probe is run by hand: one of them makes every stop write the Host's route report.
        for name in ProcessInfo.processInfo.environment.keys where name.hasPrefix("EIGHTREMOTE_") { unsetenv(name) }
        #if DEBUG
        // The lifecycle switch is read once, at the first record. This process sets it for itself, so its
        // records carry the process name of this probe and not the Host's.
        setenv("EIGHTREMOTE_HOST_LIFECYCLE", "1", 1)
        #endif
        let began = Date()
        precondition(HostLifecycleLog.Stage.systemStop.rawValue == 24, "The documents name stage=24 for a system stop")
        var records: [String] = []
        aNeverStartedSessionStopsForEveryEvent(&records)
        theRecordCarriesTheSessionsState(&records)
        let exercised = theReadingRefusesAStartAndStopsASharingSession(&records)
        theSessionTheAppBuildsReadsTheRealScreen(&records)
        #if DEBUG
        theLifecycleLogHolds(records, since: began)
        #endif
        print("PASS system stop wiring: a never-started Host session ran a whole stop for display sleep, system sleep, "
              + "the session change and a lock handed to its own watch, kept the line an earlier stop left, did nothing "
              + "for wake or return or for the same names on another centre, and stopped on the main thread"
              + (exercised ? "; a start was refused while the reading held and the once-a-second check stopped a started session" : ""))
    }

    @MainActor
    static func aNeverStartedSessionStopsForEveryEvent(_ records: inout [String]) {
        let session = HostSession()
        let counter = Counter(session)
        let workspace = NSWorkspace.shared.notificationCenter
        precondition(workspace !== NotificationCenter.default)
        let stops: [(Notification.Name, Event)] = [(NSWorkspace.screensDidSleepNotification, .displaysSlept),
                                                   (NSWorkspace.willSleepNotification, .systemWillSleep),
                                                   (NSWorkspace.sessionDidResignActiveNotification, .sessionResignedActive)]

        // A line that an earlier stop left: an event that finds sharing off must keep it.
        let left = "A line an earlier stop left"
        session.stop(reason: left)
        precondition(session.state == left)

        // Each of the three workspace events runs the whole stop.
        for (name, event) in stops {
            let before = counter.stops
            workspace.post(name: name, object: nil)
            precondition(wholeStop(from: before, to: counter.stops),
                         "\(name.rawValue) did not run a whole stop (\(counted)): \(before) -> \(counter.stops)")
            precondition(session.state == left, "\(name.rawValue) found sharing off and rewrote the line: \(session.state)")
            records.append("stage=24 a=\(event.rawValue) b=0 c=0")
        }
        precondition(!session.sharing && session.invite == nil && !session.controlEnabled)

        // The lock. Its name may not be posted, so the session's own watch is handed what the distributed
        // centre would hand it.
        guard let watch = Mirror(reflecting: session).children.first(where: { $0.label == "systemStopWatch" })?.value
                as? HostSystemStopWatch else {
            preconditionFailure("The session holds no watch under the name systemStopWatch")
        }
        let announced = NSSelectorFromString("announced:")
        precondition(watch.responds(to: announced), "The watch has no announced(_:)")
        // The lock is announced on the system's distributed centre and nowhere else.
        let registeredWith = Mirror(reflecting: watch).children.first(where: { $0.label == "distributed" })?.value as? DistributedNotificationCenter
        precondition(registeredWith === DistributedNotificationCenter.default(),
                     "The session's watch is not registered with the system's distributed centre")
        var before = counter.stops
        autoreleasepool {
            _ = watch.perform(announced, with: NSNotification(name: Notification.Name("com.apple.screenIsLocked"), object: nil))
        }
        precondition(wholeStop(from: before, to: counter.stops),
                     "A lock handed to the session's own watch did not run a whole stop (\(counted)): \(before) -> \(counter.stops)")
        precondition(session.state == left, "The lock found sharing off and rewrote the line: \(session.state)")
        records.append("stage=24 a=\(Event.screenLocked.rawValue) b=0 c=0")

        // Waking and returning to the session start nothing and stop nothing, at once or a moment later.
        let settled = counter.stops
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.post(name: name, object: nil)
        }
        precondition(counter.stops == settled, "A wake or a return did something: \(settled) -> \(counter.stops)")
        turnTheRunLoop(seconds: 0.3)
        precondition(counter.stops == settled && !session.sharing && session.state == left,
                     "A wake or a return did something a moment later: \(settled) -> \(counter.stops), \(session.state)")

        // The same names anywhere but on NSWorkspace's own centre are not the system's.
        for (name, _) in stops { NotificationCenter.default.post(name: name, object: nil) }
        precondition(counter.stops == settled, "The session listens on the wrong centre: \(settled) -> \(counter.stops)")

        // An announcement that arrives on another thread stops the session on the main thread.
        let posted = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
            posted.signal()
        }
        precondition(posted.wait(timeout: .now() + 5) == .success,
                     "The post from another thread did not return: the watch waits for the main thread")
        precondition(counter.stops == settled, "The stop ran before the main thread took it")
        let deadline = Date().addingTimeInterval(5)
        while counter.stops == settled, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        precondition(wholeStop(from: settled, to: counter.stops), "No whole stop after a post from another thread: \(counter.stops)")
        precondition(counter.offMain == 0, "The session was changed off the main thread")
        records.append("stage=24 a=\(Event.displaysSlept.rawValue) b=0 c=0")

        // A session that goes away does not stay alive through its watch, and leaves the other listening.
        final class Weak { weak var session: HostSession? }
        let released = Weak()
        var second: HostSession? = HostSession()
        released.session = second
        second = nil
        precondition(released.session == nil, "The watch keeps its session alive")
        before = counter.stops
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        precondition(wholeStop(from: before, to: counter.stops), "The first session stopped listening: \(counter.stops)")
        records.append("stage=24 a=\(Event.systemWillSleep.rawValue) b=0 c=0")
    }

    /// The record of a system stop carries the session's state bits as they were before the stop. A session
    /// that is quitting has bit 32 set; the bits of a connection (1, 2 and 4) need a real one and are not
    /// reached here.
    @MainActor
    static func theRecordCarriesTheSessionsState(_ records: inout [String]) {
        let session = HostSession()
        session.beginQuitDrain()
        precondition(session.isQuitting && session.lifecycleStateBits == 32, "A quitting session reads as \(session.lifecycleStateBits)")
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        records.append("stage=24 a=\(Event.displaysSlept.rawValue) b=32 c=0")
    }

    /// The two places where the session uses its reading of the screen, with the reading given by the probe.
    /// Returns false where the process may not record the screen: start() then ends before the reading.
    @MainActor
    static func theReadingRefusesAStartAndStopsASharingSession(_ records: inout [String]) -> Bool {
        var reading: Event?
        let session = HostSession(holding: { reading })
        let counter = Counter(session)
        defer { if session.sharing { session.stop(reason: "probe: stopped") } }
        guard session.canCapture else {
            print("NOTE not exercised: this process has no Screen Recording permission, so start() ends before its reading")
            return false
        }

        // A start is refused while the reading holds, and the window says which condition. The relay address
        // is empty, so a start that was not refused cannot get past its relay check either.
        session.useRelay = true
        session.relayAddress = ""
        for event in [Event.screenLocked, .displaysSlept, .sessionResignedActive] {
            reading = event
            session.start()
            let (began, line) = (session.sharing, session.state)
            if began { session.stop(reason: "probe: stopped at once") }
            precondition(!began, "Sharing began while the reading held \(event)")
            precondition(line == "Sharing not started: " + event.startRefusal, "A start refused for \(event) shows: \(line)")
            records.append("stage=24 a=\(event.rawValue) b=0 c=1")
        }
        reading = nil
        session.start()
        precondition(!session.sharing && !session.state.hasPrefix("Sharing not started: "),
                     "A start was refused although nothing held: \(session.state)")

        // The refusal is the same for every kind of start: through a relay or direct, from the window or
        // from a launch request, which asks for the saved identity. The condition alternates, so that each
        // line expected is not the one the start before it left.
        func refused(_ event: Event) -> String { "Sharing not started: " + event.startRefusal }
        for (relay, launchRequest, event) in [(true, true, Event.screenLocked), (false, false, .displaysSlept), (false, true, .screenLocked)] {
            session.useRelay = relay
            reading = event
            precondition(session.state != refused(event))
            session.start(requireExistingSavedIdentity: launchRequest)
            let (began, line) = (session.sharing, session.state)
            if began { session.stop(reason: "probe: stopped at once") }
            precondition(!began && line == refused(event),
                         "A start with relay \(relay), launch request \(launchRequest) was not refused for \(event): \(line)")
            records.append("stage=24 a=\(event.rawValue) b=0 c=1")
        }
        // A session with a saved connection, which is what a launch request starts and what the owner's Host
        // uses. It is made saved-connection through the argument domain, where nothing is written, and its
        // saved address is one that no tunnel on this Mac has, so that a start which was not refused ends at
        // the address check and cannot begin.
        do {
            let defaults = UserDefaults.standard
            let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            defaults.setVolatileDomain(arguments.merging(["reusableConnection": true, "tailscaleAddress": "192.0.2.1"]) { $1 },
                                       forName: UserDefaults.argumentDomain)
            let saved = HostSession(holding: { reading })
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            precondition(saved.reusableConnection && saved.tailscaleAddress == "192.0.2.1" && !saved.useRelay,
                         "The session with a saved connection was not made as intended")
            for (launchRequest, event) in [(false, Event.displaysSlept), (true, .screenLocked)] {
                reading = event
                saved.start(requireExistingSavedIdentity: launchRequest)
                precondition(!saved.sharing && saved.state == refused(event),
                             "A saved-connection start, launch request \(launchRequest), was not refused for \(event): \(saved.state)")
                records.append("stage=24 a=\(event.rawValue) b=0 c=1")
            }
            reading = nil
            saved.start()
            precondition(!saved.sharing && !saved.state.hasPrefix("Sharing not started: "),
                         "A saved-connection start with nothing holding should end at its address check: \(saved.state)")
            precondition(!HostSession().reusableConnection, "The argument domain was not put back")
        }
        session.useRelay = true
        reading = nil

        // A started session, in memory only. 192.0.2.1 is reserved for documentation and routed nowhere; the
        // start-up task that would dial it never runs, because nothing here yields the main actor.
        session.relayAddress = "192.0.2.1"
        session.relayPort = "9"
        session.start()
        precondition(session.sharing, "The start did not begin with nothing holding: \(session.state)")

        // The once-a-second check leaves it alone while nothing holds, and stops it once the reading does.
        var before = counter.stops
        session.refreshPermissions()
        precondition(session.sharing && counter.stops == before, "The check stopped a started session although nothing held")
        reading = .screenLocked
        session.refreshPermissions()
        var (off, line) = (!session.sharing, session.state)
        if !off { session.stop(reason: "probe: stopped at once") }
        precondition(off, "The check left a started session on while the reading held a locked screen")
        precondition(line == Event.screenLocked.stopReason, "After the check the window shows: \(line)")
        precondition(wholeStop(from: before, to: counter.stops), "The check did not run a whole stop (\(counted)): \(before) -> \(counter.stops)")
        records.append("stage=24 a=\(Event.screenLocked.rawValue) b=0 c=2")

        // The check leaves a session that is not started alone, whatever the reading says.
        before = counter.stops
        session.refreshPermissions()
        precondition(counter.stops == before && session.state == line, "The check ran a stop on a session that was not started")

        // Once the screen reads clear again nothing starts by itself: the owner starts sharing.
        reading = nil
        session.refreshPermissions()
        var resumed = session.sharing
        if resumed { session.stop(reason: "probe: stopped at once") }
        precondition(!resumed && session.state == line, "The check started sharing again once the screen read clear: \(session.state)")

        // An announced event on a started session shows its own reason, and a second event keeps it.
        reading = nil
        session.start()
        precondition(session.sharing, "The second start did not begin: \(session.state)")
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        (off, line) = (!session.sharing, session.state)
        if !off { session.stop(reason: "probe: stopped at once") }
        precondition(off, "Display sleep left a started session on")
        precondition(line == Event.displaysSlept.stopReason, "After display sleep the window shows: \(line)")
        records.append("stage=24 a=\(Event.displaysSlept.rawValue) b=0 c=0")
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        precondition(session.state == Event.displaysSlept.stopReason, "The second event replaced the reason with: \(session.state)")
        records.append("stage=24 a=\(Event.systemWillSleep.rawValue) b=0 c=0")
        // The same after an announced stop.
        session.refreshPermissions()
        resumed = session.sharing
        if resumed { session.stop(reason: "probe: stopped at once") }
        precondition(!resumed && session.state == Event.displaysSlept.stopReason,
                     "The check started sharing again after an announced stop: \(session.state)")

        // The once-a-second check is the same for a direct session. Without a local network a direct start
        // ends before it begins, and this step has nothing to stop.
        session.useRelay = false
        reading = nil
        session.start()
        if session.sharing {
            reading = .displaysSlept
            session.refreshPermissions()
            (off, line) = (!session.sharing, session.state)
            if !off { session.stop(reason: "probe: stopped at once") }
            precondition(off && line == Event.displaysSlept.stopReason,
                         "The check left a direct session on while the reading held a sleeping display: \(line)")
            records.append("stage=24 a=\(Event.displaysSlept.rawValue) b=0 c=2")
        } else {
            print("NOTE not exercised: the once-a-second check of a direct session, because a direct start does not begin here: \(session.state)")
        }
        return true
    }

    /// The session as the app builds it, with its own reading of this Mac's screen. On an unlocked, awake Mac
    /// nothing holds and its start goes on to the relay check. The script runs the probe a second time in a
    /// process that may not read the login session: there the same start must be refused.
    @MainActor
    static func theSessionTheAppBuildsReadsTheRealScreen(_ records: inout [String]) {
        // Where the login session cannot be read at all, the reading has to say so. This needs no permission.
        if CGSessionCopyCurrentDictionary() == nil {
            precondition(Event.holdingNow() == .sessionResignedActive,
                         "The login session cannot be read here, and the Host's reading says \(String(describing: Event.holdingNow()))")
        }
        let session = HostSession()
        defer { if session.sharing { session.stop(reason: "probe: stopped") } }
        guard session.canCapture else { return }
        session.useRelay = true
        session.relayAddress = ""
        let held = Event.holdingNow()
        session.start()
        let (began, line) = (session.sharing, session.state)
        if began { session.stop(reason: "probe: stopped at once") }
        precondition(!began, "A start with an empty relay address began")
        if let held {
            precondition(line == "Sharing not started: " + held.startRefusal,
                         "This Mac's screen reads as \(held), and the session's own start shows: \(line)")
            records.append("stage=24 a=\(held.rawValue) b=0 c=1")
            print("NOTE the session's own reading holds \(held) here and its start was refused")
        } else {
            precondition(!line.hasPrefix("Sharing not started: "), "The session's own start was refused although nothing holds: \(line)")
        }
    }

    #if DEBUG
    /// The Debug lifecycle log tells the three lines apart: c=0 an announced event, c=1 a refused start,
    /// c=2 the session's own check. Each stop is followed by the record of the stop itself; a refusal is not.
    static func theLifecycleLogHolds(_ expected: [String], since began: Date) {
        var lines: [String] = []
        let deadline = Date().addingTimeInterval(30)
        repeat {
            lines = []
            // Filtered here and not by a predicate: the store answered a predicate in about eight seconds
            // and the same entries without one in about one.
            if let store = try? OSLogStore(scope: .currentProcessIdentifier),
               let entries = try? store.getEntries(at: store.position(date: began.addingTimeInterval(-1))) {
                for case let entry as OSLogEntryLog in entries where entry.subsystem == "com.eightremote.host.lifecycle" {
                    lines.append(entry.composedMessage)
                }
            }
            if lines.filter({ $0.hasPrefix("stage=24 ") }).count >= expected.count { break }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        precondition(!lines.isEmpty, "None of this process's lifecycle records could be read back from the system log "
                     + "(is logging switched off for it, as with OS_ACTIVITY_MODE=disable?)")
        let systemStops = lines.filter { $0.hasPrefix("stage=24 ") }
        precondition(systemStops == expected, "Lifecycle records of the system stops: \(systemStops); expected \(expected)")
        for (index, line) in lines.enumerated() where line.hasPrefix("stage=24 ") {
            let stopFollows = index + 1 < lines.count && lines[index + 1].hasPrefix("stage=6 ")
            precondition(stopFollows != line.hasSuffix(" c=1"),
                         "After \(line) the log holds \(index + 1 < lines.count ? lines[index + 1] : "nothing")")
        }
    }
    #endif

    static func turnTheRunLoop(seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }
}
