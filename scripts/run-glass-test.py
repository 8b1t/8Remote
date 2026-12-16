#!/usr/bin/env python3
"""Run the guarded scroll trials for the phone-camera latency test, one Viewer mode after another.

Each trial is the ordinary guarded 30-second scroll at the selected Host settings (Native,
120 fps preset, RealTime off) with the fixture's optical marker switched on. The marker's
label says which Viewer mode a trial used, so scripts/analyze-glass-video.py can tell the
runs apart in one continuous clip:

    1  AV                 (with the Debug display-read log)
    2  Metal arrival
    3  Metal late latch   (Debug display-link mode)

A trial that is not validated is repeated once, with its label plus four (5, 6 or 7), so that
every stretch of the clip has a label of its own and the analysis uses only validated runs.

The default order puts a Metal run before and after the AV run. Metal reports the presented
time of every frame; the two Metal runs tie the camera's clock to the iPad's on both sides
of the AV run.

Start the phone recording before this script starts scrolling and stop it after the last
run. Nothing here changes the saved renderer or any Host setting: every mode is a Debug
override for that one launch.
"""
import argparse
import datetime
import json
import os
import re
import runpy
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HARNESS = ROOT / ".build/real-scroll-renderers"
SWEEP = HARNESS / "sweep.py"
SWEEP_LOG = HARNESS / "sweep-20261122.jsonl"
FIXTURE = ROOT / ".build/scroll-command-trials/motion-benchmark"
OUTPUT = ROOT / ".build/glass-test"
# Host settings selected on 23 Nov 2026 (docs/VALIDATION.md, "Selected configuration").
HOST = "quality=native preset=120 realtime=default expectrt=0 hz=57"
MODES = {
    "latch": dict(label=3, description="Metal late latch", options="displaylink=1 latelatch=1"),
    "av": dict(label=1, description="AV", options="renderer=av reads=1"),
    "metal": dict(label=2, description="Metal arrival", options=""),
}
DEFAULT_MODES = ("latch", "av", "metal")
FIRST_RUN = 58401
LAST_RUN = 65535
REPEAT_LABEL_OFFSET = 4


def next_run(log_text):
    """The run number after the highest one in the sweep log. It is also the marker's nonce and the port seed."""
    used = [json.loads(line)["run"] for line in log_text.splitlines() if line.strip()]
    return max([FIRST_RUN - 1] + used) + 1


def plan(modes, name, first_run):
    """One trial per mode: its name, run number, marker label and sweep spec."""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,39}", name):
        raise ValueError("The test name must be 1-40 letters, digits, dots, dashes or underscores")
    steps = []
    for offset, mode in enumerate(modes):
        if mode not in MODES:
            raise ValueError(f"Unknown mode {mode!r}; choose from {', '.join(MODES)}")
        run = first_run + offset
        if not 1 <= run <= LAST_RUN:
            raise ValueError("Run numbers are used up (they must stay within 1-65535)")
        entry = MODES[mode]
        trial = f"{name}-{mode}"
        spec = " ".join(part for part in (trial, str(run), HOST, entry["options"], f"optical={entry['label']}") if part)
        steps.append(dict(mode=mode, label=entry["label"], description=entry["description"], name=trial, run=run, spec=spec))
    return steps


def sweep_row(trial):
    for line in reversed(SWEEP_LOG.read_text().splitlines()):
        row = json.loads(line)
        if row["name"] == trial:
            return row
    return None


def relative_archive(archive, listing_folder):
    """A run's archive as a path relative to the run list's folder, so that the list names no home directory."""
    return None if not archive else os.path.relpath(archive, listing_folder)


def safe_result(status, text):
    """What the run list keeps of the harness's last line: a known message, never a raw command line."""
    if status == 0:
        return "validated"
    return text if isinstance(text, str) and text.startswith("Encoder-depth trial incomplete: ") else "the trial runner failed"


def run_trial(step, listing_folder=None):
    """Run one guarded trial through the sweep runner and report what it logged."""
    subprocess.run([sys.executable, str(SWEEP), step["spec"]], cwd=ROOT, check=False)
    try:
        row = sweep_row(step["name"]) or {}
    except (OSError, ValueError, KeyError):
        row = {}
    status = row.get("status", 1)
    archive = HARNESS / step["name"] / "archive-path.txt"
    return dict(label=step["label"], mode=step["mode"], description=step["description"], name=step["name"],
                run=step["run"], status=status, result=safe_result(status, row.get("result")),
                began=row.get("began"), ended=row.get("ended"),
                archive=relative_archive(archive.read_text().strip() if archive.is_file() else None,
                                         listing_folder or OUTPUT))


def never_connected_locally(trial_folder):
    """True when the harness sampled the Mac's flows during the trial and none was ever local.

    That is the signature of an iPad that is not on the Mac's Wi-Fi network: the guarded
    trials use the direct local route only. Missing or unreadable evidence claims nothing.
    """
    try:
        samples = json.loads((Path(trial_folder) / "observed-flows.json").read_text())["flows"]
        return bool(samples) and all(sample["localEstablished"] == 0 for sample in samples)
    except (OSError, ValueError, KeyError, TypeError):
        return False


def run_trials(steps, spare, trial=None, harness=HARNESS, record=lambda results: None):
    """Run every step and return (results, linked).

    A trial that was not validated is repeated once under the next spare run number. If the
    iPad never had a local connection the test stops at once and `linked` is False: repeating
    cannot help and the owner should not keep filming. `record` is called with the results so
    far after every step.
    """
    trial = trial or run_trial
    results = []
    for step in steps:
        outcome = trial(step)
        results.append(outcome)
        if outcome["status"] != 0:
            if never_connected_locally(harness / step["name"]):
                record(results)
                return results, False
            # About one guarded run in fifteen ends one step short (the capture stall); repeat it once.
            print(f"{step['name']} was not validated ({outcome['result'][:80]}); repeating it once.")
            # The repeat is one more stretch of the same clip: its own marker label keeps the two apart.
            again = dict(step, name=step["name"] + "-b", run=spare, label=step["label"] + REPEAT_LABEL_OFFSET)
            fields = step["spec"].split()
            fields[:2] = [again["name"], str(spare)]
            again["spec"] = " ".join(f"optical={again['label']}" if field == f"optical={step['label']}" else field
                                     for field in fields)
            spare += 1
            if spare <= LAST_RUN + 1 and not (harness / again["name"]).exists():
                results.append(trial(again))
        record(results)
    return results, True


def preflight(steps):
    if not SWEEP.is_file() or not FIXTURE.is_file():
        raise SystemExit("The guarded scroll harness or its fixture is missing under .build")
    # The fixture must be the build that can draw the optical marker.
    if subprocess.run([str(FIXTURE), "--print-optical-frame", "1512", "982"], capture_output=True).returncode != 0:
        raise SystemExit("The trial fixture cannot draw the optical marker; rebuild it (see scripts/test-optical-marker.sh)")
    for step in steps:
        if (HARNESS / step["name"]).exists():
            raise SystemExit(f"A trial named {step['name']} already exists; choose another --name")
    leg = runpy.run_path(str(ROOT / ".build/live-quic-typing/leg.py"))
    if not devicectl(["device", "info", "lockState", "--device", leg["device"]]):
        raise SystemExit("The paired iPad does not answer. Unlock it, keep it awake and on the same network, then retry.")
    return leg


def devicectl(arguments, timeout=60):
    """Run devicectl and say whether it succeeded. It never raises, so that no command line
    with the device's identifier can reach a traceback or a saved log."""
    try:
        return subprocess.run(["xcrun", "devicectl", *arguments], capture_output=True, text=True, timeout=timeout).returncode == 0
    except (subprocess.SubprocessError, OSError):
        return False


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--name", default=datetime.datetime.now().strftime("glass-%Y%m%d-%H%M%S"),
                        help="name of this test; trials are named NAME-latch, NAME-av, NAME-metal")
    parser.add_argument("--modes", default=",".join(DEFAULT_MODES),
                        help="comma-separated Viewer modes in order (latch, av, metal)")
    parser.add_argument("--countdown", type=int, default=10, help="seconds to wait before the first trial")
    options = parser.parse_args(arguments)
    os.chdir(ROOT)
    first = next_run(SWEEP_LOG.read_text() if SWEEP_LOG.is_file() else "")
    steps = plan([mode for mode in options.modes.split(",") if mode], options.name, first)
    leg = preflight(steps)
    folder = OUTPUT / options.name
    folder.mkdir(parents=True)
    minutes = len(steps)
    print(f"Glass test {options.name}: {len(steps)} trials of about one minute each ({', '.join(s['description'] for s in steps)}).")
    print("The fixture covers the Mac's screen during each trial. Do not touch the Mac or the iPad until this ends.")
    print(f"START THE PHONE RECORDING NOW and keep it running for about {minutes + 1} minutes.")
    for remaining in range(options.countdown, 0, -1):
        print(f"  first trial in {remaining} s", end="\r", flush=True)
        time.sleep(1)
    print()
    def record(results):
        (folder / "runs.json").write_text(json.dumps(dict(
            version=1, name=options.name, created=datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
            host=HOST, runs=results), indent=1) + "\n")

    results, linked = [], True
    try:
        results, linked = run_trials(steps, first + len(steps), trial=lambda step: run_trial(step, folder), record=record)
    finally:
        # Whatever happened, the owner must be told to stop filming before anything else can fail.
        print("\nSTOP THE PHONE RECORDING.", flush=True)
        # Leave the iPad in the plain Viewer, without any test environment.
        if not devicectl(["device", "process", "launch", "--device", leg["device"], "--terminate-existing", "com.eightremote.viewer"]):
            print("The iPad's Viewer could not be restarted; close and open it by hand.")
    good = [outcome for outcome in results if outcome["status"] == 0]
    if not linked:
        print("The test was stopped: the iPad never connected to the Mac over the local Wi-Fi.")
        print("Check that the iPad's Wi-Fi is on and joined to the same network as the Mac, then run this command again.")
        print("Nothing from this attempt needs to be kept; the clip can be deleted.")
        return 2
    print(f"{len({outcome['mode'] for outcome in good})} of {len(steps)} modes have a validated trial.")
    print(f"Put the clip into {folder.relative_to(ROOT)}/ and run:")
    print(f"  python3 scripts/analyze-glass-video.py {folder.relative_to(ROOT)}/<clip> --runs {folder.relative_to(ROOT)}/runs.json "
          f"--json {folder.relative_to(ROOT)}/report.json")
    return 0 if len({outcome["mode"] for outcome in good}) == len(steps) else 1


if __name__ == "__main__":
    sys.exit(main())
