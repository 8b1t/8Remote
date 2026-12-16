import AppKit

@main
struct SystemStopEventsProbe {
    typealias Event = HostSystemStopEvent

    static func main() {
        theEventsAreLockDisplaySleepSystemSleepAndSessionSwitch()
        eachEventListensWhereMacOSAnnouncesIt()
        theWatchListensForEveryEventUnlessToldOtherwise()
        aWorkspaceAnnouncementReachesTheHandlerOnce()
        theHostsOwnWatchHearsTheWorkspaceAndIgnoresALockNameOnIt()
        theHostsOwnWatchRegistersForTheLockOnceAndAsksForImmediateDelivery()
        wakingAndUnlockingReachNothing()
        aLockIsHeardWhileTheAppIsNotActive()
        anAnnouncementOffTheMainThreadIsHandledOnIt()
        aReleasedWatchHearsNothing()
        nothingHoldsOnAnUnlockedAwakeConsoleSession()
        aLockedScreenASleepingDisplayOrAnotherUsersSessionHolds()
        theRealSessionIsReadTheWayCoreFoundationReadsIt()
        everyEventSaysWhySharingStopped()
        anEventThatFindsSharingOffKeepsTheLineAlreadyShown()
        print("PASS system stop events: the four events, where each is announced, the lock's registration, delivery "
              + "while the app is not active, main-thread handling, release, and the state that refuses a start")
    }

    /// A watch whose workspace centre is private to the probe. Unless told otherwise it listens for the
    /// workspace sources only, so that a screen locked while the probe runs changes no result.
    final class Bench {
        static let workspaceSources = HostSystemStopWatch.systemSources.filter { $0.center == .workspace }
        let workspace = NotificationCenter()
        var heard: [Event] = []
        var watch: HostSystemStopWatch?

        init(sources: [Event.Source] = Bench.workspaceSources) {
            watch = HostSystemStopWatch(sources: sources, workspace: workspace) { [unowned self] event in
                self.heard.append(event)
            }
        }
    }

    static func spin(until done: () -> Bool = { false }, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    static func theEventsAreLockDisplaySleepSystemSleepAndSessionSwitch() {
        precondition(Event.allCases == [.screenLocked, .displaysSlept, .systemWillSleep, .sessionResignedActive])
        // The lifecycle log records these numbers; VALIDATION.md and CONTRACT.md name them.
        precondition(Event.allCases.map(\.rawValue) == [1, 2, 3, 4])
    }

    static func eachEventListensWhereMacOSAnnouncesIt() {
        func expect(_ event: Event, _ center: Event.Center, _ name: Notification.Name) {
            let source = event.source
            precondition(source.event == event, "\(event) describes another event")
            precondition(source.center == center, "\(event) listens on the wrong centre")
            precondition(source.name == name, "\(event) listens for \(source.name.rawValue)")
        }
        // The lock has no documented name: login window posts this one to the distributed centre.
        expect(.screenLocked, .distributed, Notification.Name("com.apple.screenIsLocked"))
        expect(.displaysSlept, .workspace, NSWorkspace.screensDidSleepNotification)
        expect(.systemWillSleep, .workspace, NSWorkspace.willSleepNotification)
        expect(.sessionResignedActive, .workspace, NSWorkspace.sessionDidResignActiveNotification)
    }

    static func theWatchListensForEveryEventUnlessToldOtherwise() {
        let sources = HostSystemStopWatch.systemSources
        precondition(sources.map(\.event) == Event.allCases, "The default watch leaves an event out")
        for (source, event) in zip(sources, Event.allCases) {
            precondition(source.center == event.source.center && source.name == event.source.name)
        }
    }

    static func aWorkspaceAnnouncementReachesTheHandlerOnce() {
        precondition(Bench.workspaceSources.map(\.event) == [.displaysSlept, .systemWillSleep, .sessionResignedActive])
        let bench = Bench()
        bench.workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        precondition(bench.heard == [.displaysSlept], "Display sleep: \(bench.heard)")
        bench.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        precondition(bench.heard == [.displaysSlept, .systemWillSleep], "System sleep: \(bench.heard)")
        bench.workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        precondition(bench.heard == [.displaysSlept, .systemWillSleep, .sessionResignedActive], "Session: \(bench.heard)")
    }

    /// A watch built without a list of sources is the one the Host uses: it hears every event, and it takes
    /// the lock from the distributed centre only.
    static func theHostsOwnWatchHearsTheWorkspaceAndIgnoresALockNameOnIt() {
        let workspace = NotificationCenter()
        var heard: [Event] = []
        let watch = HostSystemStopWatch(workspace: workspace) { heard.append($0) }
        // The run loop does not turn in this test, so the system's own lock cannot arrive during it.
        workspace.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        precondition(heard.isEmpty, "A lock name on the workspace centre was taken for a lock")
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.post(name: name, object: nil)
        }
        precondition(heard == [.systemWillSleep, .displaysSlept, .sessionResignedActive],
                     "The Host's own watch heard \(heard)")
        withExtendedLifetime(watch) {}
    }

    /// A distributed centre that only records what is registered with it. Nothing leaves the process
    /// through it, so the lock's own name can be used here.
    final class RecordingCenter: DistributedNotificationCenter, @unchecked Sendable {
        struct Registration {
            weak var observer: AnyObject?
            let selector: Selector
            let name: Notification.Name?
            let object: String?
            let behavior: DistributedNotificationCenter.SuspensionBehavior
        }
        var registrations: [Registration] = []
        var posts = 0

        override func addObserver(_ observer: Any, selector: Selector, name: NSNotification.Name?, object: String?,
                                  suspensionBehavior: DistributedNotificationCenter.SuspensionBehavior) {
            registrations.append(Registration(observer: observer as AnyObject, selector: selector, name: name,
                                              object: object, behavior: suspensionBehavior))
        }
        // The form without a behaviour coalesces: a notification is then held while the centre is suspended.
        override func addObserver(_ observer: Any, selector: Selector, name: NSNotification.Name?, object: String?) {
            addObserver(observer, selector: selector, name: name, object: object, suspensionBehavior: .coalesce)
        }
        override func removeObserver(_ observer: Any) {}
        override func removeObserver(_ observer: Any, name: NSNotification.Name?, object: String?) {}
        override func postNotificationName(_ name: NSNotification.Name, object: String?,
                                           userInfo: [AnyHashable: Any]?, deliverImmediately: Bool) { posts += 1 }
        override func postNotificationName(_ name: NSNotification.Name, object: String?, userInfo: [AnyHashable: Any]?,
                                           options: DistributedNotificationCenter.Options = []) { posts += 1 }
    }

    /// The lock's route, which no test may exercise by posting the system's name: the watch the Host builds
    /// registers for it on the distributed centre once, for every sender, asks for immediate delivery, and
    /// reports what arrives there as the lock.
    static func theHostsOwnWatchRegistersForTheLockOnceAndAsksForImmediateDelivery() {
        let center = RecordingCenter()
        precondition(center !== DistributedNotificationCenter.default(), "The stand-in is the system's centre")
        var heard: [Event] = []
        let watch = HostSystemStopWatch(workspace: NotificationCenter(), distributed: center) { heard.append($0) }
        precondition(center.registrations.count == 1,
                     "The Host's own watch registered \(center.registrations.map { $0.name?.rawValue ?? "every name" }) on the distributed centre")
        let lock = center.registrations[0]
        precondition(lock.name == Notification.Name("com.apple.screenIsLocked"),
                     "Registered for \(lock.name?.rawValue ?? "every name")")
        precondition(lock.object == nil, "Registered for one sender only: \(lock.object ?? "")")
        precondition(lock.behavior == .deliverImmediately,
                     "Not registered for immediate delivery (behaviour \(lock.behavior.rawValue))")
        precondition(lock.observer === watch, "Another object was registered")
        // What the centre would hand the observer, handed over directly. No centre carries the name.
        autoreleasepool {
            _ = watch.perform(lock.selector, with: NSNotification(name: Notification.Name("com.apple.screenIsLocked"),
                                                                  object: nil))
        }
        precondition(heard == [.screenLocked], "The Host's own watch made \(heard) of a lock")
        precondition(center.posts == 0, "The watch posted to the distributed centre")
    }

    static func wakingAndUnlockingReachNothing() {
        let bench = Bench()
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.didActivateApplicationNotification,
                     Notification.Name("com.apple.screenIsUnlocked")] {
            bench.workspace.post(name: name, object: nil)
        }
        precondition(bench.heard.isEmpty, "Nothing starts or stops on wake or unlock: \(bench.heard)")
    }

    /// AppKit suspends the distributed centre while the app is not active, which is when a shared Mac is
    /// locked. The lock must be heard then, not when the Host is next brought to the front.
    static func aLockIsHeardWhileTheAppIsNotActive() {
        // Where the process cannot reach the distributed notification service at all (a sandboxed runner),
        // nothing below says anything about the Host's watch.
        precondition(distributedNotificationsReachThisProcess(),
                     "Distributed notifications do not reach this process, so delivery of the lock cannot be judged here")
        // A name nobody else listens for stands in for the system's lock name.
        let stand = Notification.Name("com.eightremote.probe.lock." + UUID().uuidString)
        let bench = Bench(sources: [Event.Source(event: .screenLocked, center: .distributed, name: stand)])
        let center = DistributedNotificationCenter.default()
        center.suspended = true
        defer { center.suspended = false }
        center.postNotificationName(stand, object: nil, userInfo: nil, deliverImmediately: false)
        spin(until: { !bench.heard.isEmpty }, seconds: 5)
        precondition(bench.heard == [.screenLocked],
                     "A lock announced while the app is not active was not heard at once: \(bench.heard)")
        spin(seconds: 0.2)
        precondition(bench.heard == [.screenLocked], "Heard more than the one lock: \(bench.heard)")
    }

    /// One disposable notification posted by this process and heard by it.
    static func distributedNotificationsReachThisProcess() -> Bool {
        final class Listener: NSObject {
            var heard = false
            @objc func note(_ note: Notification) { heard = true }
        }
        let name = Notification.Name("com.eightremote.probe.roundtrip." + UUID().uuidString)
        let listener = Listener()
        let center = DistributedNotificationCenter.default()
        center.addObserver(listener, selector: #selector(Listener.note(_:)), name: name, object: nil,
                           suspensionBehavior: .deliverImmediately)
        defer { center.removeObserver(listener) }
        center.postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
        spin(until: { listener.heard }, seconds: 3)
        return listener.heard
    }

    static func anAnnouncementOffTheMainThreadIsHandledOnIt() {
        let workspace = NotificationCenter()
        var handledOnMain: [Bool] = []
        let watch = HostSystemStopWatch(sources: Bench.workspaceSources, workspace: workspace) { _ in
            handledOnMain.append(Thread.isMainThread)
        }
        let posted = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
            posted.signal()
        }
        // A watch that waited for the main thread here would never let the post return.
        precondition(posted.wait(timeout: .now() + 5) == .success,
                     "The post from another thread did not return: the watch waits for the main thread")
        spin(until: { !handledOnMain.isEmpty }, seconds: 5)
        spin(seconds: 0.2)
        precondition(handledOnMain == [true], "Not handled exactly once, on the main thread: \(handledOnMain)")
        withExtendedLifetime(watch) {}
    }

    static func aReleasedWatchHearsNothing() {
        let stand = Notification.Name("com.eightremote.probe.lock." + UUID().uuidString)
        let bench = Bench(sources: [Event.Source(event: .screenLocked, center: .distributed, name: stand),
                                    Event.Source(event: .displaysSlept, center: .workspace,
                                                 name: NSWorkspace.screensDidSleepNotification)])
        bench.watch = nil
        bench.workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        let center = DistributedNotificationCenter.default()
        center.postNotificationName(stand, object: nil, userInfo: nil, deliverImmediately: true)
        spin(seconds: 0.5)
        precondition(bench.heard.isEmpty, "A released watch still reported \(bench.heard)")
    }

    static func nothingHoldsOnAnUnlockedAwakeConsoleSession() {
        let console: [String: Any] = [kCGSessionOnConsoleKey as String: true, "kCGSessionLoginDoneKey": true]
        precondition(Event.holding(session: console, displayAsleep: false) == nil)
        // The lock key is absent on an unlocked screen; a present false or zero means the same.
        var unlocked = console
        unlocked["CGSSessionScreenIsLocked"] = false
        precondition(Event.holding(session: unlocked, displayAsleep: false) == nil)
        unlocked["CGSSessionScreenIsLocked"] = NSNumber(value: 0)
        precondition(Event.holding(session: unlocked, displayAsleep: false) == nil)
    }

    static func aLockedScreenASleepingDisplayOrAnotherUsersSessionHolds() {
        let console: [String: Any] = [kCGSessionOnConsoleKey as String: true]
        var locked = console
        locked["CGSSessionScreenIsLocked"] = true
        precondition(Event.holding(session: locked, displayAsleep: false) == .screenLocked)
        locked["CGSSessionScreenIsLocked"] = NSNumber(value: 1)
        precondition(Event.holding(session: locked, displayAsleep: false) == .screenLocked)
        precondition(Event.holding(session: console, displayAsleep: true) == .displaysSlept)
        // Both at once is reported as the lock.
        precondition(Event.holding(session: locked, displayAsleep: true) == .screenLocked)
        // Another user's session is in front, or the answer cannot be read at all: no start either.
        precondition(Event.holding(session: [kCGSessionOnConsoleKey as String: false], displayAsleep: false)
                     == .sessionResignedActive, "A session that is not on the console was not reported")
        precondition(Event.holding(session: [:], displayAsleep: false) == .sessionResignedActive,
                     "A session without a console key was not reported")
        precondition(Event.holding(session: nil, displayAsleep: false) == .sessionResignedActive,
                     "A session that cannot be read was not reported")
        // A lock key of an unexpected kind is not read as "unlocked".
        var odd = console
        odd["CGSSessionScreenIsLocked"] = "yes"
        precondition(Event.holding(session: odd, displayAsleep: false) == .screenLocked)
        // A console key of an unexpected kind is not read as "on the console".
        for value in [NSNumber(value: 2), "true"] as [Any] {
            precondition(Event.holding(session: [kCGSessionOnConsoleKey as String: value], displayAsleep: false)
                         == .sessionResignedActive, "A console key of \(value) was read as on the console")
        }
        precondition(Event.holding(session: [kCGSessionOnConsoleKey as String: NSNumber(value: 1)], displayAsleep: false) == nil,
                     "A console key of the number 1 was not read as on the console")
        // Not on the console, locked and asleep: the session is named, as the reading promises.
        precondition(Event.holding(session: [kCGSessionOnConsoleKey as String: false, "CGSSessionScreenIsLocked": true],
                                   displayAsleep: true) == .sessionResignedActive,
                     "A session that is not on the console was reported as something else because it is also locked")
    }

    /// The Host's own reading of this Mac's login session and main display, against a second reading made
    /// through Core Foundation without Swift's casts. A wrong key or a cast that fails on the system's own
    /// values would refuse every start, whatever the screen's state. The comparison holds on a locked or
    /// sleeping Mac too, so the probe does not need an unlocked one. On an unlocked, awake Mac it cannot
    /// tell this reading from one that never reports anything. The script therefore runs the probe a second
    /// time in a process that may not read the login session, where the reading must report that. What a
    /// real lock key and a sleeping display read as is left to an observation on the Mac.
    static func theRealSessionIsReadTheWayCoreFoundationReadsIt() {
        func flag(_ dictionary: CFDictionary, _ key: String) -> (present: Bool, value: Bool?) {
            let name = key as CFString
            guard let raw = CFDictionaryGetValue(dictionary, Unmanaged.passUnretained(name).toOpaque()) else {
                return (false, nil)
            }
            let object = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue()
            if CFGetTypeID(object) == CFBooleanGetTypeID() { return (true, CFBooleanGetValue((object as! CFBoolean))) }
            if CFGetTypeID(object) == CFNumberGetTypeID() {
                var number: Int64 = 0
                CFNumberGetValue((object as! CFNumber), .sInt64Type, &number)
                return (true, number == 0 ? false : number == 1 ? true : nil)
            }
            return (true, nil)
        }
        let asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        var expected: Event?
        if let session = CGSessionCopyCurrentDictionary() {
            // The header's constant kCGSessionOnConsoleKey names this string.
            let console = flag(session, "kCGSSessionOnConsoleKey")
            let lock = flag(session, "CGSSessionScreenIsLocked")
            if console.value != true {
                expected = .sessionResignedActive
            } else if lock.present && lock.value != false {
                expected = .screenLocked
            } else if asleep {
                expected = .displaysSlept
            }
        } else {
            expected = .sessionResignedActive
        }
        let read = Event.holdingNow()
        precondition(read == expected,
                     "The Host reads this Mac's session as \(String(describing: read)); Core Foundation says \(String(describing: expected))")
        if let expected { print("NOTE this Mac's session holds \(expected) right now; the live reading agreed with it") }
    }

    /// Closing the lid announces sleep and, a fifth of a second later, the lock. The second event finds
    /// sharing already off and must not wipe the line that says why.
    static func anEventThatFindsSharingOffKeepsTheLineAlreadyShown() {
        let afterSleep = Event.systemWillSleep.stateLine(sharing: true, shown: "Waiting for viewer")
        precondition(afterSleep == Event.systemWillSleep.stopReason)
        precondition(Event.screenLocked.stateLine(sharing: false, shown: afterSleep) == afterSleep)
        precondition(Event.displaysSlept.stateLine(sharing: false, shown: "Screen Recording permission was lost")
                     == "Screen Recording permission was lost")
        for event in Event.allCases {
            precondition(event.stateLine(sharing: true, shown: "anything") == event.stopReason)
        }
    }

    static func everyEventSaysWhySharingStopped() {
        let reasons = Event.allCases.map(\.stopReason)
        precondition(Set(reasons).count == reasons.count, "Two events share a reason")
        precondition(reasons.allSatisfy { $0.hasPrefix("Sharing stopped: ") && $0.count > "Sharing stopped: ".count })
        // A refused start names the condition too.
        let refusals = Event.allCases.map(\.startRefusal)
        precondition(Set(refusals).count == refusals.count, "Two events share a refusal")
        // Each line names its own event and none of the others: the window says which one it was.
        let words: [(Event, String)] = [(.screenLocked, "locked"), (.displaysSlept, "display"),
                                        (.systemWillSleep, "Mac"), (.sessionResignedActive, "session")]
        precondition(words.map(\.0) == Event.allCases)
        for (event, word) in words {
            for line in [event.stopReason, event.startRefusal] {
                precondition(line.contains(word), "\(event) does not say \"\(word)\": \(line)")
                for (other, otherWord) in words where other != event {
                    precondition(!line.contains(otherWord), "\(event) reads as \(other): \(line)")
                }
            }
        }
    }
}
