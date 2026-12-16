#!/usr/bin/env python3
"""Check the glass-test runner's planning without a device: which trials it asks for and how it numbers them."""
from pathlib import Path
import contextlib
import io
import json
import runpy
import tempfile
import unittest

runner = runpy.run_path(str(Path(__file__).with_name("run-glass-test.py")))


class Plan(unittest.TestCase):
    def test_default_order_puts_metal_runs_around_the_av_run(self):
        plan = runner["plan"](runner["DEFAULT_MODES"], "glass-x", first_run=58500)
        self.assertEqual([step["mode"] for step in plan], ["latch", "av", "metal"])
        self.assertEqual([step["label"] for step in plan], [3, 1, 2])
        self.assertEqual([step["run"] for step in plan], [58500, 58501, 58502])
        self.assertEqual([step["name"] for step in plan], ["glass-x-latch", "glass-x-av", "glass-x-metal"])

    def test_every_trial_uses_the_selected_host_settings_and_the_marker(self):
        for step in runner["plan"](runner["DEFAULT_MODES"], "glass-x", first_run=58500):
            fields = step["spec"].split()
            self.assertEqual(fields[:2], [step["name"], str(step["run"])])
            options = dict(field.split("=", 1) for field in fields[2:])
            self.assertEqual({key: options[key] for key in ("quality", "preset", "realtime", "expectrt", "hz")},
                             dict(quality="native", preset="120", realtime="default", expectrt="0", hz="57"))
            self.assertEqual(options["optical"], str(step["label"]))

    def test_each_mode_selects_its_renderer(self):
        specs = {step["mode"]: step["spec"] for step in runner["plan"](["latch", "av", "metal"], "g", first_run=1)}
        self.assertIn("displaylink=1 latelatch=1", specs["latch"])
        self.assertIn("renderer=av", specs["av"])
        self.assertIn("reads=1", specs["av"])
        for word in ("renderer=av", "displaylink", "latelatch", "reads"):
            self.assertNotIn(word, specs["metal"])

    def test_unknown_mode_is_refused(self):
        with self.assertRaises(ValueError):
            runner["plan"](["latch", "opengl"], "g", first_run=1)

    def test_run_numbers_continue_after_the_highest_used_one(self):
        log = "\n".join(json.dumps(dict(name=f"n{run}", run=run)) for run in (58270, 58405, 58339)) + "\n"
        self.assertEqual(runner["next_run"](log), 58406)
        self.assertEqual(runner["next_run"](""), 58401)

    def test_run_numbers_never_leave_the_valid_range(self):
        log = json.dumps(dict(name="last", run=65534)) + "\n"
        with self.assertRaises(ValueError):
            runner["plan"](runner["DEFAULT_MODES"], "g", first_run=runner["next_run"](log))

    def test_names_must_be_plain(self):
        for bad in ("", "a b", "../x", "x/y", "a" * 60):
            with self.assertRaises(ValueError):
                runner["plan"](["av"], bad, first_run=1)


def flows(folder, name, established):
    """A trial folder as the harness leaves it: one sample of the Mac's local flows every eight seconds."""
    trial = Path(folder) / name
    trial.mkdir()
    (trial / "observed-flows.json").write_text(json.dumps(dict(before=dict(channel=36), flows=[
        dict(elapsedSeconds=8 * (index + 1), localEstablished=count) for index, count in enumerate(established)])))
    return trial


class LocalLink(unittest.TestCase):
    def test_a_trial_in_which_the_ipad_never_reached_the_mac_locally_is_recognised(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertTrue(runner["never_connected_locally"](flows(folder, "g-latch", [0, 0, 0, 0])))

    def test_a_trial_that_had_a_local_connection_is_not(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertFalse(runner["never_connected_locally"](flows(folder, "g-latch", [0, 1, 1, 0])))

    def test_missing_or_unreadable_evidence_claims_nothing(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertFalse(runner["never_connected_locally"](Path(folder) / "absent"))
            self.assertFalse(runner["never_connected_locally"](flows(folder, "empty", [])))
            broken = flows(folder, "broken", [0])
            (broken / "observed-flows.json").write_text("{not json")
            self.assertFalse(runner["never_connected_locally"](broken))
            odd = flows(folder, "odd", [0])
            (odd / "observed-flows.json").write_text(json.dumps(dict(flows=[dict(elapsedSeconds=8)])))
            self.assertFalse(runner["never_connected_locally"](odd))


class Trials(unittest.TestCase):
    def setUp(self):
        self.steps = runner["plan"](runner["DEFAULT_MODES"], "g", first_run=58500)
        self.asked, self.specs = [], {}

    def trial(self, outcomes):
        def run(step):
            self.asked.append(step["name"])
            self.specs[step["name"]] = step["spec"]
            return dict(mode=step["mode"], label=step["label"], name=step["name"], run=step["run"],
                        status=outcomes.get(step["name"], 0), result="x")
        return run

    def test_every_mode_runs_once_when_all_are_validated(self):
        with tempfile.TemporaryDirectory() as folder:
            results, linked = runner["run_trials"](self.steps, 58503, trial=self.trial({}), harness=Path(folder))
        self.assertTrue(linked)
        self.assertEqual(self.asked, ["g-latch", "g-av", "g-metal"])
        self.assertEqual([row["status"] for row in results], [0, 0, 0])

    def test_a_failed_trial_with_a_local_connection_is_repeated_once_under_a_new_run_number(self):
        with tempfile.TemporaryDirectory() as folder:
            flows(folder, "g-av", [1, 1, 1, 1])
            with contextlib.redirect_stdout(io.StringIO()) as said:
                results, linked = runner["run_trials"](self.steps, 58503, trial=self.trial({"g-av": 1}), harness=Path(folder))
        self.assertIn("g-av was not validated", said.getvalue())
        self.assertTrue(linked)
        self.assertEqual(self.asked, ["g-latch", "g-av", "g-av-b", "g-metal"])
        self.assertEqual([(row["name"], row["run"]) for row in results][2], ("g-av-b", 58503))
        # The repeat is another stretch of the same clip: it carries its own marker label, the
        # mode's label plus four, so the analysis can tell the two attempts apart.
        self.assertEqual([row["label"] for row in results], [3, 1, 5, 2])
        self.assertEqual(self.specs["g-av-b"].split()[:2], ["g-av-b", "58503"])
        self.assertIn("optical=5", self.specs["g-av-b"].split())
        self.assertNotIn("optical=1", self.specs["g-av-b"].split())
        self.assertIn("renderer=av", self.specs["g-av-b"])

    def test_the_test_stops_at_once_when_the_ipad_had_no_local_connection(self):
        with tempfile.TemporaryDirectory() as folder:
            flows(folder, "g-latch", [0, 0, 0, 0])
            saved = []
            results, linked = runner["run_trials"](self.steps, 58503, trial=self.trial({"g-latch": 1}),
                                                   harness=Path(folder), record=lambda rows: saved.append(len(rows)))
        self.assertFalse(linked)
        self.assertEqual(self.asked, ["g-latch"], "no repeat and no further mode: the owner should not keep filming")
        self.assertEqual((len(results), saved), (1, [1]))


class Record(unittest.TestCase):
    """What goes into the run list must name no account, device or address."""

    def test_the_archive_is_stored_relative_to_the_run_list(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            archive = root / ".build/profiles/encoder-depth-scroll.abc"
            archive.mkdir(parents=True)
            listing = root / ".build/glass-test/g"
            listing.mkdir(parents=True)
            stored = runner["relative_archive"](str(archive), listing)
            self.assertEqual(stored, "../../profiles/encoder-depth-scroll.abc")
            self.assertEqual((listing / stored).resolve(), archive.resolve())
            self.assertIsNone(runner["relative_archive"](None, listing))

    def test_only_known_harness_messages_are_kept(self):
        keep = "Encoder-depth trial incomplete: Viewer channel trace differs from the requested run or service class"
        self.assertEqual(runner["safe_result"](1, keep), keep)
        self.assertEqual(runner["safe_result"](0, "glass-x-av: completed validated renderer trial"), "validated")
        for raw in ("Command '['xcrun', 'devicectl', '--device', '00008110-000A1B2C3D4E', ...]' timed out",
                    "python3 scripts/measure-encoder-depth-scroll.py --device X --host-address 100.64.0.1", "", None):
            self.assertEqual(runner["safe_result"](1, raw), "the trial runner failed")


if __name__ == "__main__":
    unittest.main()
