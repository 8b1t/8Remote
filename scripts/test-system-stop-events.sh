#!/usr/bin/env bash
# Compiles the Host's system stop events (screen lock, display sleep, system sleep, session switch) on their
# own and runs their probe. On the distributed centre the probe posts only disposable names; the system's
# names are posted only on notification centres private to the probe.
# The probe then runs a second time in a process that may not read the login session. There the Host's
# reading has to report that, which an unlocked, awake Mac gives no other way to show. Where that second
# run cannot be made (a shell that is itself sandboxed, or no sandbox-exec) the script fails, because two
# faults in the reading are caught nowhere else; SYSTEM_STOP_ALLOW_UNEXERCISED=1 accepts a run without it.
set -euo pipefail
# The source holds characters outside ASCII; sed stops at them in some multibyte locales.
export LC_ALL=C
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/system-stop-events"
mkdir -p "$build_dir" .build/module-cache
# Written only when its text differs: a second run that starts while the first compiles would otherwise
# change the file under the compiler, which then stops the first run.
events=$(echo 'import AppKit'; sed -n '/^\/\/ BEGIN HostSystemStopEvents$/,/^\/\/ END HostSystemStopEvents$/p' apple/MacHost/HostSession.swift)
if [ ! -f "$build_dir/Events.swift" ] || [ "$events" != "$(cat "$build_dir/Events.swift")" ]; then
    printf '%s\n' "$events" > "$build_dir/Events.swift"
fi
grep -q 'enum HostSystemStopEvent' "$build_dir/Events.swift" || { echo "FAIL the system stop events block was not found" >&2; exit 1; }
xcrun swiftc -parse-as-library -swift-version 5 -module-cache-path .build/module-cache \
    "$build_dir/Events.swift" apple/Tests/SystemStopEventsProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

# One rule: the process may not look up the window server, so it cannot read the login session.
# sandbox-exec cannot apply a profile inside a shell that is already sandboxed; it then exits with 71.
hidden='(version 1)(allow default)(deny mach-lookup (global-name "com.apple.windowserver.active"))'
status=0
output=$(sandbox-exec -p "$hidden" "$build_dir/probe" 2>&1) || status=$?
unexercised=""
if [ "$status" = 0 ]; then
    printf '%s\n' "$output"
    printf '%s\n' "$output" | grep -q '^NOTE this Mac.s session holds sessionResignedActive' \
        || unexercised="the login session could still be read in the restricted process"
elif printf '%s' "$output" | grep -q 'sandbox_apply\|sandbox-exec: command not found'; then
    unexercised="no restricted process could be started here"
else
    printf '%s\n' "$output" >&2
    echo "FAIL in a process that cannot read the login session" >&2
    exit 1
fi
if [ -n "$unexercised" ]; then
    echo "NOTE not exercised: $unexercised, so the reading of an unreadable session was not checked"
    [ "${SYSTEM_STOP_ALLOW_UNEXERCISED:-0}" = 1 ] || {
        echo "FAIL a check could not be made here (the NOTE above). SYSTEM_STOP_ALLOW_UNEXERCISED=1 accepts a run without it." >&2
        exit 1
    }
fi
