#!/usr/bin/env python3
"""Check the capture pause probe's planning without a device: runs, numbers, ports and command lines."""
from pathlib import Path
import json
import runpy
import unittest

probe = runpy.run_path(str(Path(__file__).with_name("run-capture-pause-probe.py")))


class Plan(unittest.TestCase):
    def plan(self, **changes):
        options = dict(name="cp", presets=["144", "120"], repair=["off", "on"], runs=2, first_run=58500,
                       pause=(700, 300), hz=57, seconds=40)
        options.update(changes)
        return probe["plan"](**options)

    def test_arms_alternate_so_drift_does_not_favour_one(self):
        steps = self.plan()
        self.assertEqual([(step["preset"], step["repair"]) for step in steps],
                         [("144", False), ("144", True), ("144", False), ("144", True),
                          ("120", False), ("120", True), ("120", False), ("120", True)])
        self.assertEqual([step["name"] for step in steps][:4], ["cp-144-off-1", "cp-144-on-1", "cp-144-off-2", "cp-144-on-2"])
        self.assertEqual([step["run"] for step in steps], list(range(58500, 58508)))

    def test_the_watch_can_run_without_making_captures(self):
        steps = self.plan(presets=["120"], repair=["off", "watch", "on"], runs=1)
        self.assertEqual([(step["name"], step["repair_mode"], step["repair"]) for step in steps],
                         [("cp-120-off-1", "off", False), ("cp-120-watch-1", "watch", False), ("cp-120-on-1", "on", True)])
        commands = [probe["host_command"](Path("/x/EightRemoteHost.app"), step) for step in steps]
        self.assertFalse(any(item.startswith("EIGHTREMOTE_CAPTURE_REPAIR") for item in commands[0]))
        self.assertIn("EIGHTREMOTE_CAPTURE_REPAIR=watch", commands[1])
        self.assertIn("EIGHTREMOTE_CAPTURE_REPAIR=1", commands[2])

    def test_a_census_has_no_fixture_and_a_bounded_length(self):
        step = probe["census_step"](name="cp", preset="120", repair_mode="on", minutes=10, run=58500)
        self.assertEqual((step["name"], step["census_minutes"], step["repair_mode"], step["preset"], step["run"]),
                         ("cp-120-census-on", 10, "on", "120", 58500))
        record = probe["settings_record"](step)
        self.assertEqual((record["censusMinutes"], record["repairMode"], record["repair"]), (10, "on", True))
        self.assertNotIn("drawPause", record)
        for bad in (dict(minutes=0), dict(minutes=31), dict(repair_mode="maybe"), dict(preset="90"), dict(name="a b"), dict(run=0)):
            options = dict(name="cp", preset="120", repair_mode="on", minutes=10, run=58500)
            options.update(bad)
            with self.assertRaises(ValueError, msg=str(bad)):
                probe["census_step"](**options)

    def test_no_run_asks_for_a_port_of_its_own(self):
        # The Viewer connects only to the saved host's own address and port, so the probe Host
        # takes the ordinary Host's place instead of a trial port.
        for step in self.plan():
            self.assertNotIn("port", step)

    def test_run_numbers_stay_in_the_valid_range(self):
        with self.assertRaises(ValueError):
            self.plan(first_run=65_530)
        with self.assertRaises(ValueError):
            self.plan(first_run=0)

    def test_unknown_settings_and_unsafe_names_are_refused(self):
        for bad in (dict(presets=["90"]), dict(repair=["maybe"]), dict(runs=0), dict(runs=13), dict(name="a b"),
                    dict(name="../x"), dict(name=""), dict(hz=20), dict(seconds=60), dict(pause=(700, 500)),
                    dict(pause=(150, 60)), dict(hz=60, seconds=49)):
            with self.assertRaises(ValueError, msg=str(bad)):
                self.plan(**bad)

    def test_the_fixture_is_asked_to_drive_itself_with_pauses_and_leave_a_trace(self):
        step = self.plan()[1]
        command = probe["fixture_command"](Path("/x/motion-benchmark"), step, Path("/y/trace.json"))
        self.assertEqual(command, ["/x/motion-benchmark", "--remote-scroll", "--foreground-test", "--response-marker", "58501",
                                   "--command-trace-file", "/y/trace.json", "--draw-pause", "700", "300",
                                   "--self-scroll", "57", "40", "45"])

    def test_the_host_resumes_ordinary_sharing_on_the_saved_port_with_the_trace(self):
        off, on = self.plan()[:2]
        command = probe["host_command"](Path("/x/EightRemoteHost.app"), off)
        self.assertEqual(command[:5], ["open", "-g", "-n", "-a", "/x/EightRemoteHost.app"])
        environment = dict(item.split("=", 1) for flag, item in zip(command, command[1:]) if flag == "--env")
        self.assertEqual(environment, dict(EIGHTREMOTE_RESUME_SAVED_SHARING="1", EIGHTREMOTE_HOST_LIFECYCLE="1",
                                           EIGHTREMOTE_HOST_DIAGNOSTICS="1", EIGHTREMOTE_TCP_MORE_ACKS="1",
                                           EIGHTREMOTE_CAPTURE_MARKER_TRACE="58500"))
        arguments = command[command.index("--args") + 1:]
        self.assertEqual(arguments, ["-streamQuality", "Native (up to 4K)", "-streamFrameRate", "144",
                                     "-fastNativeEncoder", "NO", "-adaptive60", "NO", "-lowerLatency", "NO"])
        with_repair = probe["host_command"](Path("/x/EightRemoteHost.app"), on)
        self.assertIn("EIGHTREMOTE_CAPTURE_REPAIR=1", with_repair)
        # Resuming saved sharing is refused when any test, scroll or typing switch is present, and
        # this probe must never enable remote input.
        for item in command + with_repair:
            for prefix in ("EIGHTREMOTE_TEST_", "EIGHTREMOTE_SCROLL_", "EIGHTREMOTE_TYPING_", "EIGHTREMOTE_ENABLE_REMOTE_INPUT"):
                self.assertFalse(item.startswith(prefix), item)

    def test_the_viewer_makes_its_ordinary_managed_connection_to_the_saved_host(self):
        environment = probe["viewer_environment"](saved_address="198.51.100.7", saved_port=51234)
        self.assertEqual(environment, dict(EIGHTREMOTE_TEST_HOST_ADDRESS="198.51.100.7", EIGHTREMOTE_TEST_HOST_PORT="51234",
                                           EIGHTREMOTE_TEST_MANAGED_CONNECTION="1", EIGHTREMOTE_DIAGNOSTICS="1",
                                           EIGHTREMOTE_TCP_MORE_ACKS="1"))


class Sockets(unittest.TestCase):
    LISTENING = """COMMAND   PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
EightRemo 4242 user   21u  IPv4 0x1      0t0  TCP 198.51.100.7:58500 (LISTEN)
"""
    CONNECTED = LISTENING + "EightRemo 4242 user   25u  IPv4 0x2      0t0  TCP 198.51.100.7:58500->198.51.100.9:61000 (ESTABLISHED)\n"

    def test_a_listener_and_a_connection_are_told_apart(self):
        self.assertEqual(probe["socket_states"](self.LISTENING, 58500), dict(listening=True, established=0))
        self.assertEqual(probe["socket_states"](self.CONNECTED, 58500), dict(listening=True, established=1))
        self.assertEqual(probe["socket_states"]("", 58500), dict(listening=False, established=0))

    def test_another_port_does_not_count(self):
        self.assertEqual(probe["socket_states"](self.CONNECTED, 58501), dict(listening=False, established=0))

    # Accepted Network.framework connections are not kernel sockets, so lsof never lists them;
    # nettop does, one row per flow: protocol, local.port<->remote.port, interface, state.
    FLOWS = """time,,interface,state,
EightRemoteHost.4242,,,,
tcp4 198.51.100.7:58500<->*:*,utun5,Listen,
tcp4 198.51.100.7:58500<->198.51.100.9:61000,utun5,Established,
tcp6 2001:db8::7.58500<->2001:db8::9.61001,en0,Established,
tcp4 198.51.100.7:58501<->198.51.100.9:61002,utun5,Established,
tcp4 198.51.100.7:58500<->198.51.100.9:61003,utun5,FinWait1,
udp4 198.51.100.7:58500<->198.51.100.9:61004,utun5,,
"""

    def test_established_flows_on_the_port_are_counted_from_the_flow_listing(self):
        self.assertEqual(probe["established_flows"](self.FLOWS, 58500), 2)
        self.assertEqual(probe["established_flows"](self.FLOWS, 58501), 1)
        self.assertEqual(probe["established_flows"](self.FLOWS, 5850), 0)
        self.assertEqual(probe["established_flows"]("", 58500), 0)

    def test_without_a_port_every_established_flow_counts(self):
        # A Viewer that moved to a local route is on a port that is never the saved one.
        self.assertEqual(probe["established_flows"](self.FLOWS, None), 3)
        self.assertEqual(probe["established_flows"]("", None), 0)


class OrdinaryHost(unittest.TestCase):
    LISTING = ("/x/EightRemoteHost.app/Contents/MacOS/EightRemoteHost "
               "HOME=/Users/someone EIGHTREMOTE_RESUME_SAVED_SHARING=1 SHELL=/bin/zsh EIGHTREMOTE_HOST_LIFECYCLE=1 "
               "EIGHTREMOTE_ENABLE_REMOTE_INPUT=1 EIGHTREMOTE_TCP_MORE_ACKS=1 XPC_FLAGS=0x0")

    def state(self, **changes):
        state = dict(pid=501, listening=True, connected=0, listing=self.LISTING)
        state.update(changes)
        return state

    def test_a_sharing_host_is_given_back_sharing_but_never_with_remote_input(self):
        plan = probe["restore_plan"](self.state())
        self.assertEqual(plan["switches"], ["EIGHTREMOTE_RESUME_SAVED_SHARING=1", "EIGHTREMOTE_HOST_LIFECYCLE=1",
                                            "EIGHTREMOTE_TCP_MORE_ACKS=1"])
        self.assertTrue(plan["expect_listening"])
        self.assertTrue(plan["remote_input_was_requested"], "the owner is told, the probe does not switch it on")
        command = probe["restore_command"](Path("/x/EightRemoteHost.app"), plan["switches"])
        self.assertEqual(command[:4], ["open", "-g", "-a", "/x/EightRemoteHost.app"])
        self.assertFalse(any("REMOTE_INPUT" in item for item in command))

    def test_a_host_that_was_not_sharing_is_not_made_to_share(self):
        plan = probe["restore_plan"](self.state(listening=False))
        self.assertEqual(plan["switches"], ["EIGHTREMOTE_HOST_LIFECYCLE=1", "EIGHTREMOTE_TCP_MORE_ACKS=1"])
        self.assertFalse(plan["expect_listening"])

    def test_states_that_cannot_be_given_back_are_refused_before_anything_stops(self):
        refusals = {
            "a Viewer is connected": self.state(connected=1),
            "shares without the resume switch": self.state(listing=self.LISTING.replace("EIGHTREMOTE_RESUME_SAVED_SHARING=1 ", "")),
            "a setting the probe cannot carry over": self.state(listing=self.LISTING + " EIGHTREMOTE_TRIAL_BITRATE=24000000"),
            "launch arguments": self.state(listing=self.LISTING.replace("EightRemoteHost ", "EightRemoteHost -streamFrameRate 144 ", 1)),
            # A listing that failed says nothing: it is neither "no Viewer" nor "not sharing".
            "connections could not be listed": self.state(connected=None),
            "listener could not be listed": self.state(listening=None),
            "launch could not be read": self.state(listing=" \n"),
        }
        for reason, state in refusals.items():
            with self.assertRaises(ValueError, msg=reason) as refused:
                probe["restore_plan"](state)
            self.assertIn(reason, str(refused.exception))

    def test_no_running_host_needs_no_plan(self):
        self.assertIsNone(probe["restore_plan"](dict(pid=None, listening=False, connected=0, listing="")))

    def test_a_viewer_on_a_local_route_keeps_the_ordinary_host_from_being_stopped(self):
        # The Host's own state is read with stand-ins: a listener on the saved port, and one Viewer whose
        # connection is on another port, as it is once the Viewer has moved to a local route.
        names = probe["Mac"].ordinary_state.__globals__
        saved = {name: names[name] for name in ("host_pid", "listed_sockets", "listed_flows", "subprocess")}
        asked = []

        class Listed:
            stdout, stderr, returncode = self.LISTING, "", 0

        class NoProcesses:
            @staticmethod
            def run(*arguments, **keywords):
                return Listed()

        def listed_flows(pid, port):
            asked.append(port)
            return 1 if port is None else 0

        names.update(host_pid=lambda app: 501, listed_sockets=lambda pid, port: dict(listening=True, established=0),
                     listed_flows=listed_flows, subprocess=NoProcesses)
        try:
            state = probe["Mac"](dict(port="58500")).ordinary_state()
        finally:
            names.update(saved)
        self.assertEqual(asked, [None], "the Viewer is looked for on every port")
        self.assertEqual(state["connected"], 1)
        with self.assertRaises(ValueError) as refused:
            probe["restore_plan"](state)
        self.assertIn("a Viewer is connected", str(refused.exception))

    def tools(self, **answers):
        """A stand-in for subprocess whose run() answers by the tool's name: text, (stdout, stderr, status) or an error."""
        real = probe["subprocess"]

        class Tools:
            SubprocessError, TimeoutExpired, DEVNULL = real.SubprocessError, real.TimeoutExpired, real.DEVNULL
            asked = []

            @staticmethod
            def run(command, **keywords):
                Tools.asked.append(command[0])
                answer = answers[command[0]]
                if isinstance(answer, BaseException):
                    raise answer
                stdout, stderr, status = answer if isinstance(answer, tuple) else (answer, "", 0)

                class Done:
                    pass
                Done.stdout, Done.stderr, Done.returncode = stdout, stderr, status
                return Done
        return Tools

    FLOWS = ("time,,interface,state,\nEightRemoteHost.501,,,,\n"
             "tcp4 192.0.2.7:58501<->192.0.2.9:50123,en0,Established,\n")

    def ordinary_state_with(self, **answers):
        names = probe["Mac"].ordinary_state.__globals__
        saved = {name: names[name] for name in ("host_pid", "subprocess")}
        names.update(host_pid=lambda app: 501, subprocess=self.tools(**answers))
        try:
            return probe["Mac"](dict(port="58500")).ordinary_state()
        finally:
            names.update(saved)

    def test_the_ordinary_hosts_state_is_read_from_its_listings(self):
        lsof = "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nEightRemo 501 someone 9u IPv6 0x1 0t0 TCP *:58500 (LISTEN)\n"
        state = self.ordinary_state_with(ps=self.LISTING, lsof=lsof, nettop=self.FLOWS)
        self.assertEqual((state["pid"], state["listening"], state["connected"]), (501, True, 1))
        quiet = self.ordinary_state_with(ps=self.LISTING, lsof=("", "", 1), nettop="time,,interface,state,\n")
        self.assertEqual((quiet["listening"], quiet["connected"]), (False, 0), "lsof ends with 1 when there is no such socket")

    def test_a_listing_that_fails_is_not_an_idle_host(self):
        # A tool that fails or runs out of time at that moment must not read as "no Viewer" or "not sharing":
        # a Host in the middle of a session would be stopped, or a sharing Host given back not sharing.
        real = probe["subprocess"]
        expired = real.TimeoutExpired(["tool"], 10)
        lsof = "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nEightRemo 501 someone 9u IPv6 0x1 0t0 TCP *:58500 (LISTEN)\n"
        cases = {
            "nettop runs out of time": dict(ps=self.LISTING, lsof=lsof, nettop=expired),
            "nettop cannot be started": dict(ps=self.LISTING, lsof=lsof, nettop=OSError("no such tool")),
            "nettop fails": dict(ps=self.LISTING, lsof=lsof, nettop=("", "nettop: denied", 1)),
            "nettop fails after its header": dict(ps=self.LISTING, lsof=lsof, nettop=(self.FLOWS.split("tcp4")[0], "", 1)),
            "nettop prints nothing": dict(ps=self.LISTING, lsof=lsof, nettop=""),
            "lsof dies without a word": dict(ps=self.LISTING, lsof=("", "", -9), nettop=self.FLOWS.split("tcp4")[0]),
            "lsof ends with another status": dict(ps=self.LISTING, lsof=("", "", 2), nettop=self.FLOWS.split("tcp4")[0]),
            "lsof runs out of time": dict(ps=self.LISTING, lsof=expired, nettop=self.FLOWS.split("tcp4")[0]),
            "lsof complains": dict(ps=self.LISTING, lsof=("", "lsof: WARNING: can't stat() a file system", 1), nettop=self.FLOWS.split("tcp4")[0]),
            "ps prints nothing": dict(ps=("", "", 1), lsof=lsof, nettop=self.FLOWS.split("tcp4")[0]),
        }
        for reason, answers in cases.items():
            state = self.ordinary_state_with(**answers)
            self.assertEqual(state["pid"], 501, reason)
            with self.assertRaises(ValueError, msg=reason) as refused:
                probe["restore_plan"](state)
            self.assertRegex(str(refused.exception), "could not be (listed|read)", reason)

    def test_the_waits_of_a_run_still_read_a_failed_listing_as_not_yet(self):
        # While a trial Host is awaited a failed listing only means "not yet": those waits are bounded.
        names = probe["sockets"].__globals__
        saved = names["subprocess"]
        names["subprocess"] = self.tools(lsof=probe["subprocess"].TimeoutExpired(["lsof"], 10), nettop=OSError("no such tool"))
        try:
            self.assertEqual(probe["sockets"](501, 58500), dict(listening=False, established=0))
            self.assertEqual(probe["connected"](501, 58500), 0)
        finally:
            names["subprocess"] = saved

    def test_only_plain_switch_values_are_read(self):
        listing = "/x/Host EIGHTREMOTE_TEST_LAN_BIND=fd00::1 EIGHTREMOTE_CHANNEL_TRACE_RUN_ID=0123456789abcdef0123456789abcdef EIGHTREMOTE_A=1 OTHER=1"
        self.assertEqual(probe["host_switches"](listing), ["EIGHTREMOTE_A=1"])
        self.assertEqual(probe["other_settings"](listing), 2)


class FakeMac:
    """Stands in for the Mac: an ordinary Host, trial Hosts that may refuse to die, an iPad."""

    def __init__(self, ordinary=True, listening=True, connected=0, stubborn_trials=0, restore_works=True, stop_works=True):
        self.ordinary = dict(pid=501 if ordinary else None, listening=listening and ordinary, connected=connected,
                             listing=OrdinaryHost.LISTING if ordinary else "")
        self.trials, self.stubborn = [], stubborn_trials
        self.restore_works, self.stop_works = restore_works, stop_works
        self.events, self.note, self.restored_with = [], None, None

    def ordinary_state(self):
        return dict(self.ordinary)

    def stop_ordinary(self, pid):
        self.events.append("stop ordinary")
        if self.stop_works:
            self.ordinary = dict(pid=None, listening=False, connected=0, listing="")
        return self.stop_works

    def start_ordinary(self, plan):
        self.events.append("start ordinary")
        self.restored_with = plan
        if self.restore_works:
            self.ordinary = dict(pid=777, listening=plan["expect_listening"], connected=0, listing="")
        return self.restore_works

    def stop_trial_hosts(self):
        self.events.append("stop trial hosts")
        self.trials = self.trials[:self.stubborn]
        return not self.trials

    def write_note(self, plan):
        self.note = plan

    def clear_note(self):
        self.note = None

    def plain_viewer(self):
        self.events.append("plain viewer")
        return True


class GiveBack(unittest.TestCase):
    def steps(self, count=3):
        return probe["plan"](name="cp", presets=["144"], repair=["on"], runs=count, first_run=58500,
                             pause=(700, 300), hz=57, seconds=40)

    def run_probe(self, mac, step, count=3):
        said = []
        outcome = probe["run_probe"](self.steps(count), mac, step, say=said.append)
        return outcome, "\n".join(said)

    def test_the_ordinary_host_comes_back_after_an_ordinary_probe(self):
        mac = FakeMac()
        seen = []
        outcome, said = self.run_probe(mac, lambda step: (seen.append(mac.ordinary["pid"]), (0, "ok"))[1])
        self.assertEqual(seen, [None, None, None], "every step ran with the ordinary Host stopped")
        self.assertEqual((outcome["failed"], outcome["restored"]), (0, True))
        self.assertEqual(mac.events[0], "stop ordinary")
        self.assertEqual(mac.events[-3:], ["stop trial hosts", "start ordinary", "plain viewer"])
        self.assertIsNone(mac.note)
        self.assertNotIn("EIGHTREMOTE_ENABLE_REMOTE_INPUT=1", mac.restored_with["switches"])
        self.assertIn("Remote input is off", said)

    def test_it_comes_back_after_a_step_blows_up_or_the_probe_is_terminated(self):
        for problem in (RuntimeError("boom"), SystemExit(143), KeyboardInterrupt()):
            mac = FakeMac()

            def step(_, problem=problem):
                raise problem
            try:
                self.run_probe(mac, step)
            except BaseException as raised:
                self.assertIsInstance(raised, (SystemExit, KeyboardInterrupt), type(problem).__name__)
            self.assertIn("start ordinary", mac.events, type(problem).__name__)
            self.assertEqual(mac.ordinary["pid"], 777, type(problem).__name__)

    def test_a_host_that_does_not_stop_is_still_given_its_restore(self):
        mac = FakeMac(stop_works=False)
        ran = []
        outcome, said = self.run_probe(mac, lambda step: (ran.append(step["name"]), (0, "ok"))[1])
        self.assertEqual(ran, [], "no step runs beside a Host that would not stop")
        self.assertIn("start ordinary", mac.events)
        self.assertNotIn("nothing was changed", said)
        self.assertNotEqual(outcome["exit"], 0)

    def test_a_trial_host_that_survives_stops_the_probe(self):
        mac = FakeMac(stubborn_trials=1)
        ran = []

        def step(item):
            ran.append(item["name"])
            mac.trials = [901, 902]
            return 0, "ok"
        outcome, said = self.run_probe(mac, step)
        self.assertEqual(len(ran), 1, "no further step beside a trial Host that would not stop")
        self.assertFalse(outcome["restored"], "the ordinary Host is not started beside a surviving trial Host")
        self.assertNotEqual(outcome["exit"], 0)
        self.assertIsNotNone(mac.note, "the way back stays on disk")
        self.assertIn("could not be stopped", said)

    def test_a_failed_restore_is_an_error_and_leaves_the_way_back_on_disk(self):
        mac = FakeMac(restore_works=False)
        outcome, said = self.run_probe(mac, lambda step: (0, "ok"))
        self.assertEqual((outcome["restored"], outcome["failed"]), (False, 0))
        self.assertNotEqual(outcome["exit"], 0)
        self.assertIsNotNone(mac.note)
        self.assertIn("did not come back", said)

    def test_nothing_is_stopped_when_the_state_cannot_be_given_back(self):
        mac = FakeMac(connected=1)
        with self.assertRaises(ValueError):
            self.run_probe(mac, lambda step: (0, "ok"))
        self.assertEqual(mac.events, [])
        self.assertEqual(mac.ordinary["pid"], 501)

    def test_without_an_ordinary_host_nothing_is_started_afterwards(self):
        mac = FakeMac(ordinary=False)
        outcome, _ = self.run_probe(mac, lambda step: (0, "ok"))
        self.assertNotIn("start ordinary", mac.events)
        self.assertEqual((outcome["exit"], outcome["restored"]), (0, True))

    def test_failed_steps_are_counted_and_the_probe_still_cleans_up(self):
        mac = FakeMac()
        results = iter([(0, "ok"), (1, "the iPad did not connect"), (0, "ok")])
        outcome, _ = self.run_probe(mac, lambda step: next(results))
        self.assertEqual((outcome["failed"], outcome["exit"], outcome["restored"]), (1, 1, True))


class CensusLength(unittest.TestCase):
    def test_a_census_much_shorter_than_asked_is_not_a_census(self):
        step = probe["census_step"](name="cp", preset="120", repair_mode="on", minutes=10, run=58500)
        self.assertIsNone(probe["census_problem"](dict(census=True, minutes=10.2), step))
        self.assertIsNone(probe["census_problem"](dict(census=True, minutes=9.1), step))
        self.assertIn("0.9 of 10 minutes", probe["census_problem"](dict(census=True, minutes=0.9), step))


class Words(unittest.TestCase):
    def test_a_watch_only_run_is_not_said_to_have_asked_for_repairs(self):
        row = dict(lost=4, pauses=58, repairs=dict(requested=6, watched_only=6))
        self.assertEqual(probe["result_line"](row), "4 of 58 last updates before a pause lost, 6 decisions logged, no capture")
        row = dict(lost=0, pauses=58, repairs=dict(requested=3, watched_only=0))
        self.assertEqual(probe["result_line"](row), "0 of 58 last updates before a pause lost, 3 capture requests")
        self.assertEqual(probe["result_line"](dict(lost=1, pauses=58, repairs=None)), "1 of 58 last updates before a pause lost")
        census = dict(census=True, minutes=10.2, burst_ends=dict(settled=935, silent=4), repairs=dict(requested=2, watched_only=0))
        self.assertEqual(probe["result_line"](census),
                         "10.2 minutes, 935 burst ends with an idle tail, 4 in silence, 2 capture requests")


class CaptureAge(unittest.TestCase):
    def test_the_age_of_the_running_capture_is_its_newest_sample(self):
        samples = [dict(elapsedSeconds=1.0), dict(elapsedSeconds=2.0), dict(elapsedSeconds=9.02)]
        self.assertEqual(probe["capture_age"](json.dumps(samples), written_seconds_ago=0.4), 9.02)

    def test_a_stale_or_unreadable_report_has_no_age(self):
        samples = json.dumps([dict(elapsedSeconds=30.0)])
        self.assertIsNone(probe["capture_age"](samples, written_seconds_ago=5.0), "the capture that wrote it has ended")
        for bad in ("", "[]", "{not json", json.dumps([dict(other=1)]), json.dumps(dict(elapsedSeconds=3))):
            self.assertIsNone(probe["capture_age"](bad, written_seconds_ago=0.1), bad)


class Record(unittest.TestCase):
    def test_the_saved_settings_hold_no_address(self):
        step = probe["plan"](name="cp", presets=["120"], repair=["on"], runs=1, first_run=58500,
                             pause=(700, 300), hz=57, seconds=40)[0]
        record = probe["settings_record"](step)
        self.assertEqual(record, dict(version=1, run=58500, preset="120", repair=True, repairMode="on", drawPause=[700, 300],
                                      selfScrollHz=57, selfScrollSeconds=40,
                                      route="the saved host's own address and port; the ordinary Host was stopped for the probe"))


if __name__ == "__main__":
    unittest.main()
