#!/usr/bin/env bash
# Builds the whole Host session, without and with DEBUG, and checks in a probe that a session stops when
# display sleep, system sleep, a session change or a locked screen is announced, that it refuses a start
# while its reading of the screen holds, and that its once-a-second check stops a started session then.
# The probe posts only inside its own process and never posts the lock's distributed name. It opens no
# listener, no capture and no Keychain item. Where the process has Screen Recording permission it starts a
# session in memory and stops it at once.
# Each build runs a second time in a process that may not read the login session: there the session's own
# reading has to refuse a start. The Debug build writes its lifecycle records to the system log, under the
# Host's subsystem and this probe's process name.
# What the probe cannot reach is pinned as source text first: the places that use the reading, the stop a
# system event runs, the ordinary stop, the teardown of a connection and the three functions that close the
# listeners, each whole and defined once, and the app's own session and one-second timer. A text check notices a change of form,
# not of behaviour, and says so.
# A step that could not be exercised (no Screen Recording permission, no restricted process) fails the
# script; SYSTEM_STOP_ALLOW_UNEXERCISED=1 accepts a run without it.
set -euo pipefail
# The source holds characters outside ASCII; awk stops at them in some multibyte locales.
export LC_ALL=C
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/system-stop-wiring"
mkdir -p "$build_dir/module-cache"
# The session reads launch switches from the environment; none may leak into the probe. The Debug probe
# reads its own records back from the system log, which this switch would keep out of it.
for name in $(env | sed -n 's/^\(EIGHTREMOTE_[A-Z0-9_]*\)=.*/\1/p'); do unset "$name"; done
unset OS_ACTIVITY_MODE
allow=${SYSTEM_STOP_ALLOW_UNEXERCISED:-0}

session=apple/MacHost/HostSession.swift
app=apple/MacHost/EightRemoteHostApp.swift
# A range of lines without its // comments and with white space folded: a comment or a line break is no difference.
range() { awk "$2" "$1" | sed -e 's|//.*$||' | tr -s ' \n\t' ' '; }
changed() {   # changed WHAT DETAIL: how every text check fails
    echo "FAIL the source no longer has the form pinned here for $1. $2" >&2
    echo "     This is a check of text, not of behaviour: if the behaviour is unchanged, update the piece in $0." >&2
    exit 1
}
pin() {   # pin WHAT TEXT PIECE...: every piece has to occur in the text
    local what=$1 text=$2 piece
    shift 2
    for piece in "$@"; do
        printf '%s' "$text" | grep -qF -- "$piece" && continue
        changed "$what" "Missing: $piece"
    done
}
whole() {   # whole WHAT RANGE TEXT: everything in the session's file that begins with the range's first line is exactly TEXT
    local found
    found=$(range "$session" "$2" | sed -e 's/^ //' -e 's/ $//')
    [ "$found" = "$3" ] && return
    case "$found" in
        *"$3"*) changed "$1" "The pinned text is there, and more begins with the same line: is the function defined twice?" ;;
        *) changed "$1" "Missing: $3" ;;
    esac
}
once() {   # once WHAT PATTERN: defined once in the session's file, however its first line is spaced or broken
    local count
    count=$(range "$session" '1' | { grep -oE -- "$2" || true; } | wc -l | tr -d ' ')
    [ "$count" = 1 ] && return
    changed "$1" "It is defined $count times in $session and one definition is expected."
}
# A function that is pinned whole has to equal its text: a statement that is added, dropped, moved, put under
# a condition or left to one configuration changes it, and so does a second definition that begins with the
# same line, for instance one for each configuration. A second definition whose first line is spelled another
# way is counted instead. What these checks do not see is a definition in another file, and what the pinned
# functions call in their turn beyond the three functions that close the listeners.
whole "the once-a-second check: the whole of refreshPermissions()" \
    '/^    func refreshPermissions\(\) \{$/,/^    \}$/' \
    'func refreshPermissions() { #if DEBUG let trace = scrollCommandTrace let captureCheckStart = trace.map { _ in DispatchTime.now().uptimeNanoseconds } #endif let captureAllowed = CGPreflightScreenCaptureAccess() #if DEBUG if let captureCheckStart { trace?.recordMainWork(kind: 1, startNs: captureCheckStart) } #endif if canCapture != captureAllowed { canCapture = captureAllowed } #if DEBUG let controlCheckStart = trace.map { _ in DispatchTime.now().uptimeNanoseconds } #endif let controlAllowed = HostInputPermission.granted() #if DEBUG if let controlCheckStart { trace?.recordMainWork(kind: 2, startNs: controlCheckStart) } #endif if canControl != controlAllowed { canControl = controlAllowed } if !canCapture && sharing { stop(reason: "Screen Recording permission was lost") } if !canControl && controlEnabled { setControlEnabled(false) } if sharing, let event = holding() { stop(for: event, noticedByCheck: true) } let address = localAddress if displayedLocalAddress != address { displayedLocalAddress = address } let tailscale = detectedTailscaleAddress if displayedTailscaleAddress != tailscale { displayedTailscaleAddress = tailscale } }'
pin "the refusal in start(), directly after the permission check and before sharing is switched on" \
    "$(range "$session" '/^    func start\(requireExistingSavedIdentity: Bool = false\) \{$/,/^        sharing = true$/')" \
    'func start(requireExistingSavedIdentity: Bool = false) { guard !sharing, !resettingPairing, !isQuitting else { return } refreshPermissions() guard canCapture else { state = "Grant Screen Recording access to share" return } if let event = holding() { HostLifecycleLog.record(.systemStop, event.rawValue, lifecycleStateBits, 1) state = "Sharing not started: " + event.startRefusal return }' \
    ' sharing = true'
whole "the session's own reading and watch" \
    '/^    init\(holding: /,/^    \}$/' \
    'init(holding: @escaping () -> HostSystemStopEvent? = HostSystemStopEvent.holdingNow) { self.holding = holding systemStopWatch = HostSystemStopWatch(workspace: NSWorkspace.shared.notificationCenter) { [weak self] event in MainActor.assumeIsolated { self?.stop(for: event) } } }'
whole "the stop a system event runs" \
    '/^    func stop\(for event: HostSystemStopEvent, noticedByCheck: Bool = false\) \{$/,/^    \}$/' \
    'func stop(for event: HostSystemStopEvent, noticedByCheck: Bool = false) { HostLifecycleLog.record(.systemStop, event.rawValue, lifecycleStateBits, noticedByCheck ? 2 : 0) stop(reason: event.stateLine(sharing: sharing, shown: state)) }'
whole "the whole of the ordinary stop, in its order and in every configuration" \
    '/^    func stop\(reason: String = "Sharing off"\) \{$/,/^    \}$/' \
    'func stop(reason: String = "Sharing off") { #if DEBUG guardedScrollTrialTask?.cancel() guardedScrollTrialTask = nil guardedScrollTrialTarget = nil guardedScrollTrialDeadline = nil #endif HostLifecycleLog.record(.stop, lifecycleStateBits) gracefulPeerStop?.notice.finish(close: true) gracefulPeerStop = nil #if DEBUG publishRouteReport(listenerReady: false) transportReplayConfiguration = nil lanTestInterface = nil lanTestEndpoint = nil #endif sessionID = UUID() sharing = false invite = nil listenerInvite = nil capturedDisplay = nil setControlEnabled(false) startup?.cancel() startup = nil fixedPortRetry.cancel() retireListener() stopLocalRouteListeners() tearDownCandidate() state = reason }'
whole "the whole teardown of a connection" \
    '/^    private func tearDownCandidate\(\) \{$/,/^    \}$/' \
    'private func tearDownCandidate() { #if DEBUG liveMedia?.stop() liveMedia = nil transportReplay?.cancel() transportReplay = nil retireQuicReplayGroup() testDropTask?.cancel() testDropTask = nil #endif inputDelivery?.retire() inputDelivery = nil feedbackRoute?.detach() feedbackRoute = nil presentationMetrics.executedInputs = actualExecutedInputs presentationMetrics.inputMetrics = nil inputSample = InputSample() #if DEBUG if let candidateID { performanceReport?.endSession(candidateID) inputPerformanceReport?.endSession(candidateID) } scrollCommandTrace?.finish() scrollCommandTrace = nil inputReportStarted = nil scrollBenchmarkWasOverTarget = false #endif candidateID = nil activeLocalRoute = nil subscribedToLocalRoutes = false lastLocalRouteOffer = nil videoFeedbackRequested = false authenticated = false hasSentFrame = false input?.releaseAll() input = nil inputGuard.end() streamStartup?.cancel() streamStartup = nil firstFrameDeadline?.cancel() firstFrameDeadline = nil capture?.stop() capture = nil presentationMetrics.videoMetrics = nil presentationMetrics.captureResolution = nil channel?.close() channel = nil }'
# What the ordinary stop calls to close the listeners: no session in the probe has a listener, so these three
# are checked as text only.
whole "how the saved-port listener is retired" \
    '/^    private func retireListener\(\) \{$/,/^    \}$/' \
    'private func retireListener() { guard let listener else { return } HostLifecycleLog.record(.retireListener, lifecycleStateBits) self.listener = nil retiringListener = listener listener.cancel() }'
whole "how the local route listeners are closed" \
    '/^    private func stopLocalRouteListeners\(\) \{$/,/^    \}$/' \
    'private func stopLocalRouteListeners() { localRouteContext = nil ephemeralLocalEndpoints.removeAll() localRouteRefresh?.cancel() localRouteRefresh = nil localRouteRefreshPending = false localFailedEndpoints.removeAll() localRouteMonitor?.cancel() localRouteMonitor = nil for endpoint in Array(localListeners.keys) { retireLocalRouteListener(endpoint) } }'
whole "how one local route listener is retired" \
    '/^    private func retireLocalRouteListener\(_ endpoint: HostLocalRouteBinding\.Endpoint\) \{$/,/^    \}$/' \
    'private func retireLocalRouteListener(_ endpoint: HostLocalRouteBinding.Endpoint) { guard let local = localListeners.removeValue(forKey: endpoint) else { return } retiringLocalListeners[ObjectIdentifier(local.listener)] = local.listener local.listener.cancel() }'
once "the once-a-second check, refreshPermissions()" 'func +refreshPermissions *\('
once "the session's own reading and watch, init(holding:)" 'init *\( *holding *:'
once "the stop a system event runs, stop(for:)" 'func +stop *\( *for +event *:'
once "the ordinary stop, stop(reason:)" 'func +stop *\( *reason *:'
once "the teardown of a connection, tearDownCandidate()" 'func +tearDownCandidate *\('
once "retireListener()" 'func +retireListener *\('
once "stopLocalRouteListeners()" 'func +stopLocalRouteListeners *\('
once "retireLocalRouteListener()" 'func +retireLocalRouteListener *\('
pin "the reading before a direct listener is opened" \
    "$(range "$session" '/^    func start\(requireExistingSavedIdentity: Bool = false\) \{$/,/^    func displayConfigurationChanged\(\) \{$/')" \
    'self.stop(reason: "The previous listener is still stopping. Try Start Sharing again.") return } self.refreshPermissions() guard self.sessionID == id, self.checkCapturedDisplay() else { return }'
pin "the reading before each retry of a busy port" \
    "$(range "$session" '/^    private func handleInitialBindError\(/,/^    \}$/')" \
    'self.listenerInvite == nil, self.channel == nil else { return } self.refreshPermissions() guard self.sessionID == id, self.checkCapturedDisplay() else { return } self.startListener('
pin "the app's own session and its one-second check" \
    "$(range "$app" '1')" \
    'private final class HostAppDelegate: NSObject, NSApplicationDelegate { let session = HostSession() private var quitTimer: Timer?' \
    'private var colorScheme private let permissionsTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect() var body: some View {' \
    'session.displayConfigurationChanged() } .onReceive(permissionsTimer) { _ in session.refreshPermissions() } } }'

cargo build --locked --offline --release -p eightremote-core
# One rule: the process may not look up the window server, so it cannot read the login session.
# sandbox-exec cannot apply a profile inside a shell that is already sandboxed; it then exits with 71.
hidden='(version 1)(allow default)(deny mach-lookup (global-name "com.apple.windowserver.active"))'
skipped() {       # a step was not exercised and a NOTE says which: a failure unless a run without it is accepted
    [ "$allow" = 1 ] && return
    echo "FAIL a check could not be made here (the NOTE above). SYSTEM_STOP_ALLOW_UNEXERCISED=1 accepts a run without it." >&2
    exit 1
}
unexercised() {   # unexercised WHY
    echo "NOTE not exercised: $1"
    skipped
}
for configuration in release debug; do
    flags=()
    [ "$configuration" = debug ] && flags=(-D DEBUG)
    xcrun swiftc -parse-as-library -swift-version 5 -target arm64-apple-macosx15.0 ${flags[@]+"${flags[@]}"} \
        -module-cache-path "$build_dir/module-cache" \
        apple/Shared/*.swift apple/MacHost/{HostCapture,HostInput,HostSession,HostVideoEncoder}.swift \
        apple/Tests/SystemStopWiringProbe.swift target/release/libeightremote_core.a \
        -o "$build_dir/probe-$configuration"
    output=$("$build_dir/probe-$configuration" 2>&1) || { printf '%s\n' "$output" >&2; exit 1; }
    printf '%s\n' "$output"
    # The probe names what it could not exercise (no Screen Recording permission, no local network).
    if printf '%s\n' "$output" | grep -q '^NOTE not exercised'; then
        skipped
    fi

    status=0
    output=$(sandbox-exec -p "$hidden" "$build_dir/probe-$configuration" 2>&1) || status=$?
    if [ "$status" = 0 ]; then
        printf '%s\n' "$output"
        printf '%s\n' "$output" | grep -q '^NOTE the session.s own reading holds sessionResignedActive here and its start was refused$' \
            || unexercised "in the restricted process the session's own reading was not shown to refuse a start: no permission, or the login session could still be read ($configuration)"
    elif printf '%s' "$output" | grep -q 'sandbox_apply\|sandbox-exec: command not found'; then
        unexercised "no restricted process could be started here, so the session's own reading was not run ($configuration)"
    else
        printf '%s\n' "$output" >&2
        echo "FAIL in a process that cannot read the login session ($configuration)" >&2
        exit 1
    fi
done
