#!/usr/bin/env python3
"""Capture pause probe: does ScreenCaptureKit hand the Host the last screen update before a pause?

The question is local to the Mac, so this probe needs no remote input and no particular
network route. For each run it

  1. starts the Debug trial Host in the ordinary Host's place, with ordinary saved sharing on
     the saved port, the Host's capture marker trace and, in the "on" arm, the stream silence
     watch (the Viewer connects only to the saved host's own address and port);
  2. launches the paired iPad's Debug Viewer for its ordinary managed connection, over whatever
     route reaches the saved host, only so that the Host captures and encodes;
  3. lets the scroll fixture drive itself for 40 seconds: three-pixel steps at 57 per second,
     held for 300 ms in every 700 ms, so each run has about 57 "last update before a pause";
  4. stops the Host and keeps the fixture's draw trace, the Host's capture marker trace, its
     repair log and its last per-second samples in .build/capture-pause-probe/NAME-PRESET-ARM-N/.

The ordinary Host is stopped for the length of the probe and started again afterwards: sharing
if it was sharing, and never with remote input, which only the owner switches on. The probe
refuses to start while a Viewer is connected to the ordinary Host or when it could not give the
Host's state back. The fixture covers the Mac's screen during each run: do not use the Mac until
the probe ends. Nothing here is a product setting and no saved preference is changed. Analyse
with scripts/analyze-capture-pauses.py.

Example:  python3 scripts/run-capture-pause-probe.py --name cp1 --presets 144,120 --runs 3
"""
import argparse
import datetime
import json
import os
import re
import runpy
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / ".build/ab-keyframe/trial/EightRemoteHost.app"
ORDINARY = ROOT / ".build/DerivedData/Build/Products/Debug/EightRemoteHost.app"
FIXTURE = ROOT / ".build/scroll-command-trials/motion-benchmark"
OUTPUT = ROOT / ".build/capture-pause-probe"
SWEEP_LOG = ROOT / ".build/real-scroll-renderers/sweep-20261122.jsonl"
CACHE = Path.home() / "Library/Caches/8Remote"
LAST_RUN = 65_535
REPAIR_MODES = ("off", "watch", "on")
TAIL_SECONDS = 5
QUALITY = "Native (up to 4K)"


def plan(name, presets, repair, runs, first_run, pause, hz, seconds):
    """One step per run. Arms alternate inside a preset so that drift does not favour one."""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,39}", name or ""):
        raise ValueError("The name must be 1-40 letters, digits or hyphens")
    if not presets or any(preset not in ("60", "120", "144") for preset in presets):
        raise ValueError("Presets are 60, 120 or 144")
    if not repair or any(arm not in REPAIR_MODES for arm in repair):
        raise ValueError("Repair arms are off, watch or on")
    if not 1 <= runs <= 12:
        raise ValueError("Between 1 and 12 runs per arm")
    period, length = pause
    if not (200 <= period <= 2_000 and 60 <= length <= 400 and length * 2 <= period):
        raise ValueError("The pause must be 60-400 ms in a period of 200-2000 ms, at most half of it")
    if not (30 <= hz <= 120 and 5 <= seconds <= 49 and hz * seconds <= 2_800):
        raise ValueError("The self-driven scroll takes 30-120 steps per second for 5-49 seconds, at most 2800 steps")
    steps, run = [], first_run
    for preset in presets:
        for index in range(1, runs + 1):
            for arm in repair:
                if not 1 <= run <= LAST_RUN:
                    raise ValueError("Run numbers are exhausted")
                steps.append(dict(name=f"{name}-{preset}-{arm}-{index}", run=run, preset=preset, repair=arm == "on",
                                  repair_mode=arm, pause=[period, length], hz=hz, seconds=seconds))
                run += 1
    return steps


def census_step(name, preset, repair_mode, minutes, run):
    """One session without the fixture: whatever the Mac's screen shows, for a bounded time."""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,39}", name or ""):
        raise ValueError("The name must be 1-40 letters, digits or hyphens")
    if preset not in ("60", "120", "144") or repair_mode not in REPAIR_MODES:
        raise ValueError("Presets are 60, 120 or 144; repair is off, watch or on")
    # The capture trace holds 65,536 pictures: nine minutes of unbroken 120 fps motion, far more of ordinary use.
    if not 1 <= minutes <= 30 or not 1 <= run <= LAST_RUN:
        raise ValueError("A census takes 1-30 minutes and a run number from 1 to 65535")
    return dict(name=f"{name}-{preset}-census-{repair_mode}", run=run, preset=preset, repair=repair_mode == "on",
                repair_mode=repair_mode, census_minutes=minutes)


def fixture_command(fixture, step, trace):
    return [str(fixture), "--remote-scroll", "--foreground-test", "--response-marker", str(step["run"]),
            "--command-trace-file", str(trace), "--draw-pause", str(step["pause"][0]), str(step["pause"][1]),
            "--self-scroll", str(step["hz"]), str(step["seconds"]), str(step["seconds"] + TAIL_SECONDS)]


def host_command(app, step):
    """The trial Host with ordinary saved sharing on the saved port. Input stays off."""
    environment = dict(EIGHTREMOTE_RESUME_SAVED_SHARING="1", EIGHTREMOTE_HOST_LIFECYCLE="1",
                       EIGHTREMOTE_HOST_DIAGNOSTICS="1", EIGHTREMOTE_TCP_MORE_ACKS="1",
                       EIGHTREMOTE_CAPTURE_MARKER_TRACE=str(step["run"]))
    if step["repair_mode"] != "off":
        environment["EIGHTREMOTE_CAPTURE_REPAIR"] = "1" if step["repair_mode"] == "on" else "watch"
    command = ["open", "-g", "-n", "-a", str(app)]
    for key, value in environment.items():
        command += ["--env", f"{key}={value}"]
    return command + ["--args", "-streamQuality", QUALITY, "-streamFrameRate", step["preset"],
                      "-fastNativeEncoder", "NO", "-adaptive60", "NO", "-lowerLatency", "NO"]


def viewer_environment(saved_address, saved_port):
    return dict(EIGHTREMOTE_TEST_HOST_ADDRESS=saved_address, EIGHTREMOTE_TEST_HOST_PORT=str(saved_port),
                EIGHTREMOTE_TEST_MANAGED_CONNECTION="1", EIGHTREMOTE_DIAGNOSTICS="1", EIGHTREMOTE_TCP_MORE_ACKS="1")


def host_switches(listing):
    """This app's on/off switches in a process listing that includes the environment (ps eww)."""
    return [token for token in listing.split() if re.fullmatch(r"EIGHTREMOTE_[A-Z0-9_]+=[01]", token)]


def other_settings(listing):
    """How many of this app's settings in such a listing are not plain 0/1 switches.

    Their values could hold an address, a path or a secret, so the probe never copies them.
    """
    return sum(1 for token in listing.split()
               if re.fullmatch(r"EIGHTREMOTE_[A-Z0-9_]+=.*", token) and not re.fullmatch(r"EIGHTREMOTE_[A-Z0-9_]+=[01]", token))


def launch_arguments(listing):
    """Arguments between the executable and the first environment entry of such a listing."""
    found = []
    for token in listing.split()[1:]:
        if re.match(r"[A-Za-z_][A-Za-z0-9_]*=", token):
            break
        found.append(token)
    return found


RESUME = "EIGHTREMOTE_RESUME_SAVED_SHARING=1"


def restore_plan(state):
    """How to give the ordinary Host back, decided before it is stopped. None when none runs.

    state: pid, listening (sharing on the saved port), connected (established Viewer flows) and
    listing (its ps eww line). Raises ValueError when the state could not be reproduced or a
    Viewer is connected; nothing has been stopped at that point. The plan fails closed: sharing
    is resumed only if the Host was sharing, and remote input is never requested.
    """
    if not state["pid"]:
        return None
    # A listing that failed says nothing. It is not "no Viewer" and not "not sharing": read that way, a Host
    # in the middle of a session would be stopped, or a sharing Host given back not sharing.
    if state["connected"] is None:
        raise ValueError("the ordinary Host's connections could not be listed, so a session in progress cannot be ruled out")
    if state["listening"] is None:
        raise ValueError("the ordinary Host's listener could not be listed, so it is not known whether it shares")
    if state["connected"]:
        raise ValueError("a Viewer is connected to the ordinary Host; end that session first")
    listing = state["listing"]
    if not listing.strip():
        raise ValueError("the ordinary Host's launch could not be read, so its switches cannot be carried over")
    if launch_arguments(listing):
        raise ValueError("the ordinary Host was started with launch arguments the probe cannot carry over")
    if other_settings(listing):
        raise ValueError("the ordinary Host has a setting the probe cannot carry over")
    switches = host_switches(listing)
    if state["listening"] and RESUME not in switches:
        raise ValueError("the ordinary Host shares without the resume switch, so the probe could not make it share again")
    keep = [switch for switch in switches
            if not switch.startswith("EIGHTREMOTE_ENABLE_REMOTE_INPUT=") and (state["listening"] or switch != RESUME)]
    return dict(switches=keep, expect_listening=bool(state["listening"]),
                remote_input_was_requested="EIGHTREMOTE_ENABLE_REMOTE_INPUT=1" in switches)


def restore_command(app, switches):
    command = ["open", "-g", "-a", str(app)]
    for switch in switches:
        command += ["--env", switch]
    return command


def restore_text(plan):
    """What the owner would type to start the ordinary Host as the plan would."""
    flags = " ".join(f"--env {switch}" for switch in plan["switches"])
    return f'open -g -a "$PWD/{ORDINARY.relative_to(ROOT)}" {flags}'.rstrip()


def socket_states(lsof_text, port):
    """Whether the Host listens on the port and how many connections to it are established."""
    lines = lsof_text.splitlines()
    return dict(listening=any(line.rstrip().endswith(f":{port} (LISTEN)") for line in lines),
                established=sum(f":{port}->" in line and line.rstrip().endswith("(ESTABLISHED)") for line in lines))


def established_flows(nettop_text, port):
    """Established TCP flows on the Host's port, from `nettop -L 1 -n -p PID -J interface,state`.

    Accepted Network.framework connections are not kernel sockets, so lsof never lists them.
    A row reads "tcp4 local:port<->remote:port,interface,state," (IPv6 puts a dot before the port).
    With no port every established flow counts: a Viewer that moved to a local route is on another port.
    """
    count = 0
    for row in nettop_text.splitlines():
        fields = row.split(",")
        if len(fields) < 3 or fields[2] != "Established" or not fields[0].startswith(("tcp4 ", "tcp6 ")):
            continue
        local = fields[0].split(" ", 1)[1].split("<->", 1)[0]
        count += port is None or re.split(r"[.:]", local)[-1] == str(port)
    return count


def capture_age(report_text, written_seconds_ago):
    """Seconds the Host's current capture has run, from its per-second report, or None.

    The report restarts with every capture and is rewritten each second while one runs, so a
    report older than a few seconds belongs to a capture that has ended.
    """
    if written_seconds_ago > 3:
        return None
    try:
        age = json.loads(report_text)[-1]["elapsedSeconds"]
    except (ValueError, KeyError, IndexError, TypeError):
        return None
    return age if isinstance(age, (int, float)) and not isinstance(age, bool) else None


def settings_record(step):
    record = dict(version=1, run=step["run"], preset=step["preset"], repair=step["repair"], repairMode=step["repair_mode"],
                  route="the saved host's own address and port; the ordinary Host was stopped for the probe")
    if "census_minutes" in step:
        record["censusMinutes"] = step["census_minutes"]
    else:
        record.update(drawPause=step["pause"], selfScrollHz=step["hz"], selfScrollSeconds=step["seconds"])
    return record


def host_pids(app):
    executable = str(app / "Contents/MacOS/EightRemoteHost")
    listing = subprocess.check_output(["ps", "-axo", "pid=,comm="], text=True)
    return [int(line.split(maxsplit=1)[0]) for line in listing.splitlines() if line.strip().endswith(executable)]


def host_pid(app):
    found = host_pids(app)
    if len(found) > 1:
        raise RuntimeError("More than one Host is running from that bundle")
    return found[0] if found else None


def sockets(pid, port):
    """The Host's sockets on the port while a run waits for them: a listing that failed reads as none yet."""
    try:
        listing = subprocess.run(["lsof", "-a", "-p", str(pid), "-nP", f"-iTCP:{port}"],
                                 capture_output=True, text=True, timeout=10).stdout
    except (subprocess.SubprocessError, OSError):
        listing = ""
    return socket_states(listing, port)


def connected(pid, port):
    """The Host's established flows while a run waits for them: a listing that failed reads as none yet."""
    try:
        flows = subprocess.run(["nettop", "-L", "1", "-n", "-p", str(pid), "-J", "interface,state"],
                               capture_output=True, text=True, timeout=10).stdout
    except (subprocess.SubprocessError, OSError):
        flows = ""
    return established_flows(flows, port)


def listed_sockets(pid, port):
    """socket_states() of the process, or None when lsof could not list its sockets.

    For a decision that must not be made on a guess, such as stopping the ordinary Host.
    """
    try:
        done = subprocess.run(["lsof", "-a", "-p", str(pid), "-nP", f"-iTCP:{port}"], capture_output=True, text=True, timeout=10)
    except (subprocess.SubprocessError, OSError):
        return None
    # lsof ends with 1 and no output when the process has no such socket. Anything on stderr is a failure,
    # and so is any other status: an lsof that was killed prints nothing and has listed nothing.
    if done.stderr.strip() or done.returncode not in (0, 1):
        return None
    return socket_states(done.stdout, port)


def listed_flows(pid, port):
    """established_flows() of the process, or None when nettop could not list its flows."""
    try:
        done = subprocess.run(["nettop", "-L", "1", "-n", "-p", str(pid), "-J", "interface,state"],
                              capture_output=True, text=True, timeout=10)
    except (subprocess.SubprocessError, OSError):
        return None
    # nettop prints its header line also for a process without connections.
    if done.returncode != 0 or "interface" not in done.stdout:
        return None
    return established_flows(done.stdout, port)


def devicectl(arguments, timeout=60):
    """Run devicectl and say whether it succeeded. It never raises, so that no command line
    with the device's identifier can reach a traceback or a saved log."""
    try:
        return subprocess.run(["xcrun", "devicectl", *arguments], capture_output=True, text=True, timeout=timeout).returncode == 0
    except (subprocess.SubprocessError, OSError):
        return False


def wait_for(condition, seconds, every=0.35):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        value = condition()
        if value:
            return value
        time.sleep(every)
    return None


def fresh(path, since):
    return path.is_file() and path.stat().st_mtime >= since


def stop_hosts(app):
    """Stop every Host running from a bundle: ask, wait, then force. True when none is left."""
    try:
        for pid in host_pids(app):
            os.kill(pid, signal.SIGTERM)
        if wait_for(lambda: not host_pids(app), 8):
            return True
        for pid in host_pids(app):
            os.kill(pid, signal.SIGKILL)
        return bool(wait_for(lambda: not host_pids(app), 4))
    except (OSError, subprocess.SubprocessError):
        return False


def run_step(step, leg, app=APP, fixture=FIXTURE):
    """Run one probe run. Returns (status, result): 0 when every record was collected."""
    folder = OUTPUT / step["name"]
    folder.mkdir(parents=True)
    (folder / "probe.json").write_text(json.dumps(settings_record(step), indent=1) + "\n")
    for stale in ("host-capture-markers.json", "host-capture-repairs.json"):
        (CACHE / stale).unlink(missing_ok=True)
    launched = time.time()
    scroll = keep_awake = None
    try:
        subprocess.run(host_command(app, step), check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
        pid = wait_for(lambda: host_pid(app), 12)
        port = int(leg["port"])
        # Resuming saved sharing has taken from 2 to more than 20 seconds on this Mac.
        if not pid or not wait_for(lambda: sockets(pid, port)["listening"], 60):
            return 1, "the trial Host did not open its listener (saved sharing was not resumed)"
        print(f"    {step['name']}: Host listening {time.time() - launched:.0f} s after launch", flush=True)
        if not devicectl(["device", "process", "launch", "--device", leg["device"], "--terminate-existing",
                          "--environment-variables", json.dumps(viewer_environment(leg["saved"], port)),
                          "com.eightremote.viewer"]):
            return 1, "the Viewer could not be launched on the iPad"
        if not wait_for(lambda: connected(pid, port), 40, every=1.0):
            return 1, "the iPad did not connect to the trial Host"
        # The Viewer's first connection is often replaced by a second one within seconds, and each
        # starts a new capture. Wait for one capture that has run for eight seconds: that is also
        # past the first seconds of a stream, which the silence watch skips.
        samples = CACHE / "host-performance.json"

        def settled():
            if not fresh(samples, launched):
                return None
            age = capture_age(samples.read_text(), time.time() - samples.stat().st_mtime)
            return age if age is not None and age >= 8 else None
        if not wait_for(settled, 60, every=0.5):
            return 1, "no capture kept running for eight seconds"
        print(f"    {step['name']}: capture steady {time.time() - launched:.0f} s after launch", flush=True)
        if "census_minutes" in step:
            # No fixture: the capture sees whatever the Mac's screen shows for this long.
            seconds = step["census_minutes"] * 60
            keep_awake = subprocess.Popen(["caffeinate", "-di", "-t", str(seconds + 30)])
            until = time.monotonic() + seconds
            while time.monotonic() < until:
                time.sleep(min(5, max(0.1, until - time.monotonic())))
                if host_pid(app) != pid:
                    return 1, "the probe Host stopped during the census"
        else:
            with (folder / "source.log").open("w") as log:
                scroll = subprocess.Popen(fixture_command(fixture, step, folder / "fixture-command-trace.json"),
                                          stdout=log, stderr=subprocess.STDOUT)
            keep_awake = subprocess.Popen(["caffeinate", "-di", "-w", str(scroll.pid)])
            try:
                scroll.wait(timeout=step["seconds"] + TAIL_SECONDS + 20)
            except subprocess.TimeoutExpired:
                return 1, "the fixture did not finish"
            if scroll.returncode != 0:
                return 1, f"the fixture ended with status {scroll.returncode}"
        still_connected = connected(pid, port)
        if not fresh(samples, launched):
            return 1, "the Host wrote no per-second samples"
        shutil.copyfile(samples, folder / "host-performance.json")
        # The Host writes its capture records when the capture ends. End the session from the
        # iPad first: the plain Viewer does not connect by itself.
        ended = time.time()
        devicectl(["device", "process", "launch", "--device", leg["device"], "--terminate-existing", "com.eightremote.viewer"])
        needed = ["host-capture-markers.json"] + (["host-capture-repairs.json"] if step["repair_mode"] != "off" else [])
        written = wait_for(lambda: all(fresh(CACHE / name, ended) for name in needed), 15)
        if written:
            # Copy before the Host stops: a later capture would write the same files again.
            for name in needed:
                shutil.copyfile(CACHE / name, folder / name)
        os.kill(pid, signal.SIGTERM)
        wait_for(lambda: host_pid(app) is None, 10)
        if not written:
            return 1, "the Host did not write its capture records when the session ended"
        if not still_connected:
            return 1, "the iPad's connection ended before the run did"
        return 0, "records collected"
    finally:
        for process in (scroll, keep_awake):
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        stop_hosts(app)


NOTE = OUTPUT / "ORDINARY-HOST-STOPPED.txt"


class Mac:
    """What the probe does to this Mac and the iPad, in one place so that tests can stand in for it."""

    def __init__(self, leg):
        self.leg, self.port = leg, int(leg["port"])

    def ordinary_state(self):
        pid = host_pid(ORDINARY)
        if not pid:
            return dict(pid=None, listening=False, connected=0, listing="")
        listing = subprocess.run(["ps", "eww", "-o", "command=", "-p", str(pid)], capture_output=True, text=True, timeout=10).stdout
        # The Viewer is looked for on every port: stopping a Host that has one would end a session in the
        # middle, and with local routes allowed its connection is not on the saved port. A listing that
        # failed stays None, and restore_plan() then refuses before anything is stopped.
        listed = listed_sockets(pid, self.port)
        return dict(pid=pid, listening=None if listed is None else listed["listening"], connected=listed_flows(pid, None),
                    listing=listing)

    def stop_ordinary(self, pid):
        # No Viewer is connected (restore_plan refused otherwise), so no remote input is held
        # that the Host's own quit path would have to release.
        os.kill(pid, signal.SIGTERM)
        return bool(wait_for(lambda: host_pid(ORDINARY) is None, 10))

    def start_ordinary(self, plan):
        subprocess.run(restore_command(ORDINARY, plan["switches"]), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
        pid = wait_for(lambda: host_pid(ORDINARY), 12)
        if not pid:
            return False
        return not plan["expect_listening"] or bool(wait_for(lambda: sockets(pid, self.port)["listening"], 60))

    def stop_trial_hosts(self):
        return stop_hosts(APP)

    def write_note(self, plan):
        OUTPUT.mkdir(parents=True, exist_ok=True)
        NOTE.write_text("A capture pause probe stopped the ordinary 8Remote Host and has not yet started it again.\n"
                        "If no probe is running, start it from the project folder with:\n\n  " + restore_text(plan) + "\n\n"
                        + ("Remote input had been requested at its launch; allow it in the Host window when you want it.\n"
                           if plan["remote_input_was_requested"] else "") + "Then delete this file.\n")

    def clear_note(self):
        NOTE.unlink(missing_ok=True)

    def plain_viewer(self):
        # Leave the iPad in the plain Viewer, without any test environment.
        return devicectl(["device", "process", "launch", "--device", self.leg["device"], "--terminate-existing", "com.eightremote.viewer"])


def _guarded(action):
    try:
        return action()
    except Exception:   # clean-up goes on whatever one action does
        return None


def run_probe(steps, mac, step, say=print):
    """Stop the ordinary Host, run every step, and give the Host back whatever happens.

    `step(item)` runs one step and returns (status, result). Returns results, failed (steps),
    restored (the ordinary Host is back, or none had been running) and exit. Raises ValueError
    before anything is stopped when the Host's state could not be given back.
    """
    plan = restore_plan(mac.ordinary_state())
    results, aborted = [], None
    try:
        if plan is not None:
            mac.write_note(plan)
            if not mac.stop_ordinary(mac.ordinary_state()["pid"]):
                aborted = "The ordinary Host did not stop when asked; no run was made."
        for item in steps:
            if aborted:
                break
            if not mac.stop_trial_hosts():
                aborted = "A trial Host could not be stopped; no further run was made."
                break
            try:
                status, result = step(item)
            except (OSError, subprocess.SubprocessError, RuntimeError) as problem:
                status, result = 1, type(problem).__name__
            results.append((item, status, result))
    finally:
        # From here on nothing may cut the clean-up short.
        handlers = {}
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            try:
                handlers[number] = signal.signal(number, signal.SIG_IGN)
            except (ValueError, OSError):
                pass
        clear = bool(_guarded(mac.stop_trial_hosts))
        restored = clear
        if not clear:
            say("  WARNING: a trial Host could not be stopped."
                + (f" The ordinary Host was not started beside it; see {NOTE.relative_to(ROOT)}." if plan is not None else ""))
        elif plan is not None:
            restored = bool(_guarded(lambda: mac.start_ordinary(plan)))
            if restored:
                _guarded(mac.clear_note)
                say("  the ordinary Host is running again" + (" and sharing" if plan["expect_listening"] else ", not sharing, as before"))
                if plan["remote_input_was_requested"]:
                    say("  Remote input is off: it had been requested when the Host was started, and the probe does not "
                        "switch it on. Allow it in the Host window when you want it.")
            else:
                say(f"  WARNING: the ordinary Host did not come back. The command that starts it is in {NOTE.relative_to(ROOT)}.")
        _guarded(mac.plain_viewer)
        for number, handler in handlers.items():
            _guarded(lambda number=number, handler=handler: signal.signal(number, handler))
    if aborted:
        say(f"  {aborted}")
    failed = sum(status != 0 for _, status, _ in results)
    return dict(results=results, failed=failed, restored=restored, exit=0 if not failed and not aborted and restored else 1)


def census_problem(row, step):
    """Why a census is not one, or None. The capture trace is the last capture only."""
    if row["minutes"] < 0.9 * step["census_minutes"]:
        return f"the capture covered only {row['minutes']:.1f} of {step['census_minutes']} minutes (it was restarted)"
    return None


def result_line(row):
    """One line for a collected run, from its analysis."""
    if row.get("census"):
        ends = row["burst_ends"]
        line = f"{row['minutes']:.1f} minutes, {ends['settled']} burst ends with an idle tail, {ends['silent']} in silence"
    else:
        line = f"{row['lost']} of {row['pauses']} last updates before a pause lost"
    done = row["repairs"]
    if done:
        logged_only = done["requested"] > 0 and done["watched_only"] == done["requested"]
        line += (f", {done['requested']} decisions logged, no capture" if logged_only else f", {done['requested']} capture requests")
    return line


def preflight(steps):
    if not (APP / "Contents/MacOS/EightRemoteHost").is_file() or not FIXTURE.is_file():
        raise SystemExit("The trial Host bundle or the scroll fixture is missing under .build")
    check = subprocess.run([str(FIXTURE), "--self-scroll", "57"], capture_output=True, text=True)
    if "--self-scroll requires" not in check.stderr:
        raise SystemExit("The trial fixture cannot drive itself; rebuild it (see scripts/test-self-scroll-fixture.sh)")
    if host_pids(APP):
        raise SystemExit("A trial Host is already running; stop it first")
    if len(host_pids(ORDINARY)) > 1:
        raise SystemExit("More than one ordinary Host is running; quit all but one first")
    if not host_pids(ORDINARY) and subprocess.run(["pgrep", "-x", "EightRemoteHost"], capture_output=True).returncode == 0:
        raise SystemExit("Another 8Remote Host is running from an unexpected place; stop it first")
    if NOTE.is_file():
        if not host_pids(ORDINARY):
            raise SystemExit(f"An earlier probe did not give the ordinary Host back. Read {NOTE.relative_to(ROOT)} first.")
        NOTE.unlink()
    for step in steps:
        if (OUTPUT / step["name"]).exists():
            raise SystemExit(f"A probe run named {step['name']} already exists; choose another --name")
    leg = runpy.run_path(str(ROOT / ".build/live-quic-typing/leg.py"))
    if not devicectl(["device", "info", "lockState", "--device", leg["device"]]):
        raise SystemExit("The paired iPad does not answer. Unlock it and keep it awake, then retry.")
    return leg


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--name", default=datetime.datetime.now().strftime("cp-%Y%m%d-%H%M%S"))
    parser.add_argument("--presets", default="144,120", help="comma-separated frame-rate presets (60, 120, 144)")
    parser.add_argument("--repair", default="off,on",
                        help="comma-separated arms: off, watch (decisions logged, no capture), on (the stream silence watch with repair)")
    parser.add_argument("--census", type=int, metavar="MINUTES",
                        help="no fixture: record what the capture delivers from the Mac's own screen for this long "
                             "(one preset, one repair arm)")
    parser.add_argument("--runs", type=int, default=3, help="runs per arm and preset")
    parser.add_argument("--pause", default="700/300", help="PERIOD/PAUSE in milliseconds")
    parser.add_argument("--hz", type=int, default=57)
    parser.add_argument("--seconds", type=int, default=40)
    options = parser.parse_args(arguments)
    os.chdir(ROOT)
    glass = runpy.run_path(str(ROOT / "scripts/run-glass-test.py"))
    first = glass["next_run"](SWEEP_LOG.read_text() if SWEEP_LOG.is_file() else "")
    period, _, length = options.pause.partition("/")
    if options.census is not None:
        if "," in options.presets or "," in options.repair:
            parser.error("--census takes one preset and one repair arm")
        steps = [census_step(options.name, options.presets, options.repair, options.census, first)]
    else:
        steps = plan(options.name, options.presets.split(","), options.repair.split(","), options.runs, first,
                     (int(period), int(length)), options.hz, options.seconds)
    leg = preflight(steps)
    analysis = runpy.run_path(str(ROOT / "scripts/analyze-capture-pauses.py"))
    if options.census is not None:
        print(f"Capture census {options.name}: {options.census} minutes of the Mac's own screen, no fixture.")
    else:
        print(f"Capture pause probe {options.name}: {len(steps)} runs of about one minute. The fixture covers the Mac's screen.")

    def one(step):
        began = time.time()
        status, result = run_step(step, leg)
        if status == 0:
            try:
                row = analysis["analyze_run"](OUTPUT / step["name"])
                problem = census_problem(row, step) if "census_minutes" in step else None
                status, result = (1, problem) if problem else (0, result_line(row))
            except (OSError, KeyError, ValueError, IndexError, TypeError) as problem:
                status, result = 1, f"records not usable ({problem})"
        print(f"  {step['name']}: {result}", flush=True)
        with SWEEP_LOG.open("a") as log:
            log.write(json.dumps(dict(name=step["name"], run=step["run"], status=status, began=began, ended=time.time(),
                                      spec=f"capture pause probe preset={step['preset']} repair={step['repair_mode']} "
                                           + (f"census={step['census_minutes']}min" if "census_minutes" in step else
                                              f"pause={step['pause'][0]}/{step['pause'][1]} hz={step['hz']}"),
                                      result=result)) + "\n")
        return status, result

    def interrupted(number, frame):
        # A terminated probe must still give the ordinary Host back: run_probe's clean-up does it.
        raise SystemExit(128 + number)
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    try:
        outcome = run_probe(steps, Mac(leg), one)
    except ValueError as refusal:
        raise SystemExit(f"Nothing was stopped: {refusal}.")
    collected = len(outcome["results"]) - outcome["failed"]
    print(f"\n{collected} of {len(steps)} runs collected. Analyse with:")
    print(f"  python3 scripts/analyze-capture-pauses.py {OUTPUT.relative_to(ROOT)}/{options.name}-*")
    return outcome["exit"]


if __name__ == "__main__":
    sys.exit(main())
