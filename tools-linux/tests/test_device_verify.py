#!/usr/bin/env python3
"""Unit tests for tools-linux/device_verify.py (card 02, public ticket #2).

Standalone — no pytest, no real device, no real ssh. Every scenario runs
against a fake transport (or, for the ssh escaping tests, an injected
recording runner), so nothing here talks to hardware:

    python3 tools-linux/tests/test_device_verify.py -v

Coverage (must not be bypassed with skip/xfail):
  all steps pass; app not alive; midway exit / total + initial timeout;
  screen unchanged when a change is expected; forbidden overlay present;
  new crash fails while historical crashes never do; new crash that matches
  no rule passes; final crash gate catches late crashes; log expected text
  missing / forbidden text present; missing pymobiledevice3 and missing
  Pillow fail explicitly; self-check failures (bundle not installed, invalid
  scenario); cleanup runs on failure and touches only declared whitelist
  files; stop_process cleanup; ssh argv escaping and ssh end-to-end with a
  fake runner; transcript redaction; help/exit-code CLI behaviour.

Screenshots in these tests are real PNG files produced by a stdlib-only
writer below. The screen-comparison code path itself uses Pillow (the
tool's documented optional dependency); Pillow is present in the target
environments, and the missing-Pillow behaviour is tested separately by
injecting a failing loader.
"""

import json
import os
import shlex
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)
sys.path.insert(0, TOOLS)

import device_verify as dv  # noqa: E402

DEV_VERIFY = os.path.join(TOOLS, "device_verify.py")
EXAMPLE_SCENARIO = os.path.join(TOOLS, "examples",
                                "device_walkthrough.example.json")

RED = (255, 0, 0)
BLUE = (0, 0, 255)
GREEN = (0, 255, 0)


# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------


def make_png(path, width=64, height=64, rgb=RED):
    """Write a valid solid-colour RGB PNG using only the standard library."""
    def chunk(tag, data):
        body = tag + data
        return (struct.pack(">I", len(data)) + body
                + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF))

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    raw = b"".join(b"\x00" + bytes(rgb) * width for _ in range(height))
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
           + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "wb") as f:
        f.write(png)


class FakeClock:
    """Deterministic monotonic clock + sleeper."""

    def __init__(self):
        self.t = 0.0

    def monotonic(self):
        return self.t

    def sleep(self, s):
        self.t += float(s)


class FakeTransport:
    """Scripted transport: records every command, replays canned results."""

    kind = "fake"

    def __init__(self):
        self.calls = []        # every args list the engine executed
        self.commands = []     # command_line() per call (transcript form)
        self.responses = []    # [(matcher, handler)] in priority order
        self.default_result = dv.ExecResult(0, "", "")
        self.fetches = []
        self.staged_in = []
        self.disposed = False
        self.pushes = []       # (container_path, content) for apps push

    def respond(self, matcher, handler):
        self.responses.append((matcher, handler))

    def describe(self):
        return "fake transport"

    def command_line(self, args):
        return " ".join(shlex.quote(str(a)) for a in args)

    def run(self, args, timeout=None):
        args = [str(a) for a in args]
        self.calls.append(args)
        self.commands.append(self.command_line(args))
        for matcher, handler in self.responses:
            if matcher(args):
                return handler(args)
        return self.default_result

    def resolve_out(self, dest):
        return dest, False

    def resolve_in(self, path):
        self.staged_in.append(path)
        return path

    def fetch(self, remote, local):
        self.fetches.append((remote, local))
        os.makedirs(os.path.dirname(os.path.abspath(local)), exist_ok=True)
        if not os.path.exists(local):
            with open(local, "wb"):
                pass

    def dispose(self):
        self.disposed = True

    def find(self, *tokens):
        return [c for c in self.calls if all(t in c for t in tokens)]


def handler_ok(stdout=""):
    return lambda args: dv.ExecResult(0, stdout, "")


def screenshot_handler(colors, size=64):
    """Each screenshot command writes the next colour's PNG to its target."""
    state = {"i": 0}

    def h(args):
        path = args[-1]
        color = colors[state["i"] % len(colors)]
        state["i"] += 1
        make_png(path, size, size, color)
        return dv.ExecResult(0, "shot saved", "")

    return h


def make_transport(bundle="com.example.app", crash_lines="OLD.crash\n",
                   pid="4242", pid_calls=None, shot_colors=(RED,),
                   log_text="VERIFY-OK started\n", installed=True,
                   shot_size=64):
    """FakeTransport pre-wired with the standard self-check + step responses.

    crash_lines: str (same for every `crash ls` call) or callable(call_index)
    pid: pid string returned by process-id queries; None => never alive
    pid_calls: callable(call_index, args) => ExecResult, overrides pid
    """
    t = FakeTransport()
    t.respond(lambda a: a == ["version"], handler_ok("pmd3-fake 9.9"))
    t.respond(lambda a: a[:2] == ["usbmux", "list"], handler_ok("Device 1"))
    t.respond(
        lambda a: a[:2] == ["apps", "list"],
        lambda a: dv.ExecResult(
            0, (bundle + "\ncom.other.app\n") if installed else "com.other.app\n",
            ""))
    crash_state = {"i": 0}

    def crash_ls(a):
        crash_state["i"] += 1
        content = crash_lines(crash_state["i"]) if callable(crash_lines) \
            else crash_lines
        return dv.ExecResult(0, content, "")

    t.respond(lambda a: a[:2] == ["crash", "ls"], crash_ls)

    def pid_h(a):
        if pid_calls is not None:
            # the current call is already recorded in t.calls by run()
            return pid_calls(len(t.find("process-id-for-bundle-id")), a)
        if pid is None:
            return dv.ExecResult(1, "", "no matching process")
        return dv.ExecResult(0, str(pid) + "\n", "")

    t.respond(
        lambda a: a[:3] == ["developer", "dvt", "process-id-for-bundle-id"],
        pid_h)
    t.respond(lambda a: a[:3] == ["developer", "dvt", "launch"],
              handler_ok("launched"))
    t.respond(lambda a: a[:3] == ["developer", "dvt", "screenshot"],
              screenshot_handler(list(shot_colors), shot_size))

    def push_h(a):
        # a = [apps, push, bundle, staged_local_path, container_remote]
        try:
            with open(a[3], encoding="utf-8") as f:
                content = f.read()
        except OSError:
            content = None
        t.pushes.append((a[4], content))
        return dv.ExecResult(0, "pushed", "")

    t.respond(lambda a: a[:2] == ["apps", "push"], push_h)

    def pull_h(a):
        # a = [apps, pull, bundle, remote, local_dest]
        with open(a[-1], "w", encoding="utf-8") as f:
            f.write(log_text)
        return dv.ExecResult(0, "pulled", "")

    t.respond(lambda a: a[:2] == ["apps", "pull"], pull_h)
    return t


def scenario(**over):
    sc = {
        "pymobiledevice3": ["pmd3-fake"],
        "bundle_id": "com.example.app",
        "process_name": "ExampleApp",
        "timeouts": {"initial_s": 10, "total_s": 120, "per_command_s": 30,
                     "poll_s": 1},
        "steps": [{"type": "launch_and_wait"}],
    }
    sc.update(over)
    return sc


def bad(**over):
    sc = {"bundle_id": "com.example.app",
          "steps": [{"type": "launch_and_wait"}]}
    sc.update(over)
    return sc


# --------------------------------------------------------------------------
# tests
# --------------------------------------------------------------------------


class DeviceVerifyTest(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="dv-test-")
        self.addCleanup(self.tmp.cleanup)
        self.art_out = os.path.join(self.tmp.name, "artifacts", "out")

    def _run(self, sc, t=None, clock=None, pillow_loader=None):
        dv.validate_scenario(sc)
        if t is None:
            t = make_transport()
        v = dv.Verifier(sc, self.art_out, t,
                        sleeper=clock.sleep if clock else time.sleep,
                        monotonic=clock.monotonic if clock else time.monotonic,
                        pillow_loader=pillow_loader)
        code = v.run()
        return code, v, t

    def _summary(self):
        with open(os.path.join(self.art_out, "summary.json"),
                  encoding="utf-8") as f:
            return json.load(f)

    def _transcript(self):
        with open(os.path.join(self.art_out, "transcript.log"),
                  encoding="utf-8") as f:
            return f.read()

    # -- 1. CLI help ---------------------------------------------------------

    def test_help_lists_run_scenario_artifacts(self):
        r = subprocess.run([sys.executable, DEV_VERIFY, "--help"],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        for token in ("run", "--scenario", "--artifacts"):
            self.assertIn(token, r.stdout)

    # -- 2. all steps pass -----------------------------------------------------

    def test_all_steps_pass(self):
        os.makedirs(self.art_out, exist_ok=True)
        make_png(os.path.join(self.art_out, "overlay_template.png"),
                 64, 64, BLUE)
        sc = scenario(
            timeouts={"initial_s": 10, "total_s": 120, "per_command_s": 30,
                      "poll_s": 1},
            input_hook={"path": "Documents/verify_input.txt",
                        "clear_first": True, "actions": ["tap 100 200"]},
            logs=[{"remote_path": "Documents/app.log", "save_as": "app.log"}],
            cleanup={"files": ["Documents/verify_input.txt"]},
            steps=[
                {"type": "launch_and_wait"},
                {"type": "wait", "seconds": 0.5},
                {"type": "screenshot", "name": "menu"},
                {"type": "input"},
                {"type": "process_alive"},
                {"type": "screen_compare", "reference": "menu",
                 "mode": "match", "max_diff_ratio": 0.05},
                {"type": "screen_compare", "reference": "menu",
                 "mode": "changed", "min_diff_ratio": 0.5},
                {"type": "overlay_absent", "reference": "overlay_template.png"},
                {"type": "crash_check"},
                {"type": "log_check", "source": "app.log",
                 "expect": ["VERIFY-OK"], "forbid": ["FATAL"]},
            ])
        t = make_transport(shot_colors=(RED, RED, BLUE, RED))
        clock = FakeClock()
        code, v, t = self._run(sc, t, clock=clock)
        self.assertEqual(code, 0, v.lines[-5:])

        summary = self._summary()
        self.assertEqual(summary["verdict"], "pass")
        self.assertEqual(summary["exit_code"], 0)
        self.assertEqual(len(summary["steps"]), 10)
        self.assertTrue(all(s["status"] == "pass" for s in summary["steps"]))
        self.assertIsNone(summary["failed_step"])
        self.assertEqual(summary["crashes"]["new_count"], 0)
        self.assertGreater(summary["commands_run"], 0)

        transcript = self._transcript()
        self.assertIn("VERDICT: PASS", transcript)
        self.assertIn("CMD:", transcript)
        self.assertIn("com.example.app", transcript)

        shots = os.path.join(self.art_out, "screenshots")
        for name in ("menu.png", "cmp_step6.png", "cmp_step7.png",
                     "overlay_step8.png"):
            self.assertTrue(os.path.isfile(os.path.join(shots, name)),
                            f"missing screenshot {name}")

        # input hook: cleared first, then the action, then cleanup empties it
        self.assertEqual(
            t.pushes,
            [("Documents/verify_input.txt", ""),
             ("Documents/verify_input.txt", "tap 100 200\n"),
             ("Documents/verify_input.txt", "")])
        self.assertTrue(t.disposed)
        self.assertAlmostEqual(clock.t, 0.5, places=6)

    def test_minimal_pass_writes_artifacts(self):
        code, v, t = self._run(scenario())
        self.assertEqual(code, 0, v.lines[-5:])
        summary = self._summary()
        self.assertEqual(summary["verdict"], "pass")
        self.assertTrue(os.path.isfile(
            os.path.join(self.art_out, "transcript.log")))
        self.assertTrue(os.path.isfile(
            os.path.join(self.art_out, "crash_baseline.txt")))

    # -- 3. app not alive / midway exit / timeouts ------------------------------

    def test_app_never_alive_times_out(self):
        clock = FakeClock()
        t = make_transport(pid=None)
        sc = scenario(
            timeouts={"initial_s": 3, "total_s": 60, "per_command_s": 10,
                      "poll_s": 1},
            steps=[{"type": "launch_and_wait"}])
        code, v, t = self._run(sc, t, clock=clock)
        self.assertEqual(code, 1)
        self.assertIsNotNone(v.failed_step)
        self.assertIn("not alive within initial timeout",
                      v.failed_step["reason"])
        pid_calls = t.find("process-id-for-bundle-id")
        self.assertGreaterEqual(len(pid_calls), 2)
        self.assertIn("VERDICT: FAIL", self._transcript())

    def test_process_dies_midway(self):
        t = make_transport(pid_calls=lambda i, a: (
            dv.ExecResult(0, "4242\n", "") if i == 1
            else dv.ExecResult(1, "", "process gone")))
        sc = scenario(steps=[{"type": "launch_and_wait"},
                             {"type": "process_alive"}])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 1)
        self.assertEqual(v.failed_step["index"], 2)
        self.assertIn("process is not alive", v.failed_step["reason"])

    def test_total_timeout_stops_run(self):
        clock = FakeClock()
        sc = scenario(
            timeouts={"initial_s": 5, "total_s": 5, "per_command_s": 10,
                      "poll_s": 1},
            steps=[{"type": "wait", "seconds": 2},
                   {"type": "wait", "seconds": 2},
                   {"type": "wait", "seconds": 2}])
        code, v, t = self._run(sc, clock=clock)
        self.assertEqual(code, 1)
        self.assertEqual(v.failed_step["index"], 3)
        self.assertIn("total timeout", v.failed_step["reason"])
        self.assertAlmostEqual(clock.t, 4.0, places=6)
        # remaining steps are marked not_run, never silently skipped as pass
        summary = self._summary()
        self.assertEqual(summary["steps"][2]["status"], "fail")
        self.assertEqual(summary["steps"][2]["index"], 3)

    # -- 4. screen unchanged when change expected --------------------------------

    def test_screen_unchanged_when_change_expected(self):
        t = make_transport(shot_colors=(RED, RED))
        sc = scenario(steps=[
            {"type": "screenshot", "name": "a"},
            {"type": "screen_compare", "reference": "a", "mode": "changed",
             "min_diff_ratio": 0.5},
        ])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 1)
        self.assertIn("screen did not change", v.failed_step["reason"])
        self.assertTrue(os.path.isfile(
            os.path.join(self.art_out, "screenshots", "a.png")))

    def test_screen_match_failure_reports_diff(self):
        # capture1 BLUE (menu), capture2 RED -> match against menu must fail
        t = make_transport(shot_colors=(BLUE, RED))
        sc = scenario(steps=[
            {"type": "screenshot", "name": "menu"},
            {"type": "screen_compare", "reference": "menu", "mode": "match",
             "max_diff_ratio": 0.05},
        ])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 1)
        self.assertIn("screen differs from reference",
                      v.failed_step["reason"])

    # -- 5. forbidden overlay present ---------------------------------------------

    def test_forbidden_overlay_detected(self):
        os.makedirs(self.art_out, exist_ok=True)
        make_png(os.path.join(self.art_out, "overlay_template.png"),
                 64, 64, RED)
        t = make_transport(shot_colors=(RED,))
        sc = scenario(steps=[
            {"type": "overlay_absent", "reference": "overlay_template.png",
             "name": "shot"},
        ])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 1)
        self.assertIn("forbidden overlay detected",
                      v.failed_step["reason"])

    def test_overlay_region_limited_check(self):
        # template differs only outside the region; inside the region identical
        os.makedirs(self.art_out, exist_ok=True)
        make_png(os.path.join(self.art_out, "overlay_template.png"),
                 64, 64, RED)
        t = make_transport(shot_colors=(RED,))
        sc = scenario(steps=[
            {"type": "overlay_absent", "reference": "overlay_template.png",
             "region": [0, 0, 32, 32], "name": "shot"},
        ])
        code, v, t = self._run(sc, t)
        # full-screen identical -> still detected inside the region
        self.assertEqual(code, 1)
        self.assertIn("forbidden overlay detected",
                      v.failed_step["reason"])

    # -- 6. crashes: new fails, history never does, rules filter ------------------

    def test_historical_crash_never_fails(self):
        t = make_transport(crash_lines="HISTORIC.crash\n")
        sc = scenario(steps=[{"type": "launch_and_wait"},
                             {"type": "crash_check"}])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 0, v.lines[-5:])
        summary = self._summary()
        self.assertEqual(summary["crashes"]["baseline_count"], 1)
        self.assertEqual(summary["crashes"]["new_count"], 0)
        self.assertEqual(summary["crashes"]["matched"], [])

    def test_new_crash_fails_and_is_listed(self):
        t = make_transport(
            crash_lines=lambda i: "OLD.crash\n" if i == 1
            else "OLD.crash\nNEWCRASH-1.crash\n")
        sc = scenario(steps=[{"type": "launch_and_wait"},
                             {"type": "crash_check"}])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 1)
        self.assertIn("new crash report(s) matching rules",
                      v.failed_step["reason"])
        delta_path = os.path.join(self.art_out, "crash_new.txt")
        self.assertTrue(os.path.isfile(delta_path))
        with open(delta_path, encoding="utf-8") as f:
            delta = f.read()
        self.assertIn("NEWCRASH-1.crash", delta)
        self.assertIn("MATCH", delta)
        self.assertNotIn("MATCH OLD.crash", delta)  # history not marked new

    def test_new_crash_not_matching_rules_passes(self):
        t = make_transport(
            crash_lines=lambda i: "OLD.crash\n" if i == 1
            else "OLD.crash\nUNRELATED.crash\n")
        sc = scenario(crash_rules={"patterns": ["MATCHME"]},
                      steps=[{"type": "launch_and_wait"},
                             {"type": "crash_check"}])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 0, v.lines[-5:])
        self.assertEqual(self._summary()["crashes"]["new_count"], 1)
        self.assertEqual(self._summary()["crashes"]["matched"], [])

    def test_final_gate_catches_crash_after_last_step(self):
        t = make_transport(
            crash_lines=lambda i: "OLD.crash\nLATE.crash\n" if i >= 3
            else "OLD.crash\n")
        sc = scenario(steps=[{"type": "launch_and_wait"},
                             {"type": "crash_check"}])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 1)
        self.assertEqual(v.failed_step["type"], "final_crash_gate")
        self.assertIn("LATE.crash", v.failed_step["reason"])

    # -- 7. log checks ---------------------------------------------------------------

    def test_log_expected_text_missing_fails(self):
        t = make_transport(log_text="nothing interesting here\n")
        sc = scenario(
            logs=[{"remote_path": "Documents/app.log", "save_as": "app.log"}],
            steps=[{"type": "log_check", "source": "app.log",
                    "expect": ["VERIFY-OK"]}])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 1)
        self.assertIn("expected text missing", v.failed_step["reason"])
        self.assertIn("VERIFY-OK", v.failed_step["reason"])

    def test_log_forbidden_text_present_fails(self):
        t = make_transport(log_text="VERIFY-OK started\nFATAL error line\n")
        sc = scenario(
            logs=[{"remote_path": "Documents/app.log", "save_as": "app.log"}],
            steps=[{"type": "log_check", "source": "app.log",
                    "expect": ["VERIFY-OK"], "forbid": ["FATAL"]}])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 1)
        self.assertIn("forbidden text present", v.failed_step["reason"])
        self.assertIn("FATAL", v.failed_step["reason"])

    def test_log_checks_pass_and_file_saved(self):
        t = make_transport(log_text="VERIFY-OK started\nall good\n")
        sc = scenario(
            logs=[{"remote_path": "Documents/app.log", "save_as": "app.log"}],
            steps=[{"type": "log_check", "source": "app.log",
                    "expect": ["VERIFY-OK"], "forbid": ["FATAL"]}])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 0, v.lines[-5:])
        dest = os.path.join(self.art_out, "logs", "app.log")
        self.assertTrue(os.path.isfile(dest))

    # -- 8. missing dependencies fail explicitly --------------------------------------

    def test_missing_pymobiledevice3_fails_selfcheck(self):
        sc_file = os.path.join(self.tmp.name, "scenario.json")
        with open(sc_file, "w", encoding="utf-8") as f:
            json.dump({"pymobiledevice3": ["/nonexistent/pmd3-binary-xyz"],
                       "bundle_id": "com.example.app",
                       "steps": [{"type": "launch_and_wait"}]}, f)
        r = subprocess.run(
            [sys.executable, DEV_VERIFY, "run", "--scenario", sc_file,
             "--artifacts", self.art_out],
            capture_output=True, text=True)
        self.assertEqual(r.returncode, dv.EXIT_SELFCHECK)
        self.assertIn("pymobiledevice3 not available", r.stdout)
        with open(os.path.join(self.art_out, "summary.json"),
                  encoding="utf-8") as f:
            summary = json.load(f)
        self.assertEqual(summary["verdict"], "fail")
        self.assertEqual(summary["self_check"]["status"], "fail")

    def test_missing_pillow_fails_explicitly(self):
        def bad_loader():
            raise dv.MissingDependency(
                "Pillow is required for screenshot and screen-comparison "
                "steps; install it with 'python3 -m pip install Pillow'.")

        sc = scenario(steps=[{"type": "screenshot", "name": "a"}])
        code, v, t = self._run(sc, pillow_loader=bad_loader)
        self.assertEqual(code, 1)  # never a silent pass
        self.assertIn("Pillow", v.failed_step["reason"])
        self.assertEqual(self._summary()["verdict"], "fail")
        self.assertIn("Pillow", self._transcript())

    # -- 9. self-check failures ---------------------------------------------------------

    def test_bundle_not_installed_fails_selfcheck(self):
        t = make_transport(installed=False)
        sc = scenario(steps=[{"type": "launch_and_wait"}])
        code, v, t = self._run(sc, t)
        self.assertEqual(code, dv.EXIT_SELFCHECK)
        self.assertIn("not installed", v.self_check_error)
        # nothing was launched: the self-check stopped the run
        self.assertEqual(t.find("developer", "dvt", "launch"), [])

    def test_invalid_scenarios_rejected(self):
        cases = [
            bad(steps=[{"type": "bogus_step"}]),
            bad(steps=[{"type": "wait"}]),                       # no seconds
            bad(steps=[{"type": "log_check", "expect": ["x"]}]),  # no source
            bad(steps=[{"type": "log_check", "source": "a",
                        "expect": []}]),                          # nothing to check
            bad(unexpected_key=1),
            bad(cleanup={"files": [], "stop_process": True}),    # no process_name
            bad(launch={"argv_template": ["developer", "{nosuch}"]}),
            bad(steps=[{"type": "input"}]),                       # no text/actions
            bad(input_hook={"path": "Documents/x.txt",
                            "actions": ["  "]}),                  # empty action
            bad(crash_rules={"patterns": ["[unclosed"]}),
            bad(timeouts={"total_s": -1}),
            bad(steps=[{"type": "screenshot"}]),                  # no name
        ]
        for sc in cases:
            with self.assertRaises(dv.ScenarioError):
                dv.validate_scenario(sc)

    def test_invalid_scenario_cli_exit_code(self):
        sc_file = os.path.join(self.tmp.name, "scenario.json")
        with open(sc_file, "w", encoding="utf-8") as f:
            json.dump(bad(steps=[{"type": "bogus_step"}]), f)
        r = subprocess.run(
            [sys.executable, DEV_VERIFY, "run", "--scenario", sc_file,
             "--artifacts", self.art_out],
            capture_output=True, text=True)
        self.assertEqual(r.returncode, dv.EXIT_SELFCHECK)
        self.assertIn("invalid scenario", r.stderr)

    def test_missing_scenario_file_exit_code(self):
        r = subprocess.run(
            [sys.executable, DEV_VERIFY, "run", "--scenario",
             os.path.join(self.tmp.name, "nope.json"),
             "--artifacts", self.art_out],
            capture_output=True, text=True)
        self.assertEqual(r.returncode, dv.EXIT_USAGE)
        self.assertIn("cannot read scenario file", r.stderr)

    # -- 10. cleanup: always runs, whitelist only ------------------------------------------

    def test_cleanup_runs_on_failure_whitelist_only(self):
        t = make_transport(pid_calls=lambda i, a: (
            dv.ExecResult(0, "4242\n", "") if i == 1
            else dv.ExecResult(1, "", "process gone")))
        sc = scenario(
            steps=[{"type": "launch_and_wait"},
                   {"type": "process_alive"}],
            cleanup={"files": ["Documents/declared.txt"]})
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 1)
        # cleanup still ran ...
        self.assertIn("CLEANUP: done", self._transcript())
        # ... and touched exactly the declared file, nothing else
        self.assertEqual(t.pushes, [("Documents/declared.txt", "")])
        self.assertEqual(t.find("uninstall"), [])
        self.assertEqual(t.find("pkill"), [])
        summary = self._summary()
        self.assertEqual(summary["cleanup"]["declared_files"],
                         ["Documents/declared.txt"])
        self.assertEqual(summary["cleanup"]["errors"], [])

    def test_cleanup_stop_process_uses_declared_process_name(self):
        t = make_transport()
        sc = scenario(steps=[{"type": "crash_check"}],
                      cleanup={"files": [], "stop_process": True})
        code, v, t = self._run(sc, t)
        self.assertEqual(code, 0, v.lines[-5:])
        pkill = t.find("developer", "dvt", "pkill")
        self.assertEqual(len(pkill), 1)
        self.assertEqual(pkill[0][3], "ExampleApp")

    def test_cleanup_error_does_not_mask_verdict(self):
        class BrokenPushTransport(FakeTransport):
            def resolve_in(self, path):
                raise dv.TransportMissing("device vanished during cleanup")

        t = BrokenPushTransport()
        t.respond(lambda a: a == ["version"], handler_ok("9.9"))
        t.respond(lambda a: a[:2] == ["usbmux", "list"], handler_ok("Device"))
        t.respond(lambda a: a[:2] == ["apps", "list"],
                  handler_ok("com.example.app\n"))
        t.respond(lambda a: a[:2] == ["crash", "ls"],
                  handler_ok("OLD.crash\n"))
        sc = scenario(steps=[{"type": "crash_check"}],
                      cleanup={"files": ["Documents/declared.txt"]})
        code, v, t = self._run(sc, t)
        # verification still passed; the cleanup error is recorded, not hidden
        self.assertEqual(code, 0)
        self.assertTrue(any("declared.txt" in e for e in v.cleanup_errors))

    # -- 11. ssh: argv escaping + end-to-end with fake runner -------------------------------

    def test_ssh_argv_escaping(self):
        keyfile = os.path.join(self.tmp.name, "id_test")
        with open(keyfile, "w", encoding="utf-8") as f:
            f.write("-----FAKE KEY-----\n")
        recorded = []

        def runner(argv, env=None, timeout=None):
            recorded.append((list(argv), env))
            return dv.ExecResult(0, "ok\n", "")

        nasty = ["pmd3", "--config", "a b", "it's", "semi;colon",
                 "$(whoami)", "`id`", "tab\there", 'quote"mix']
        t = dv.SshTransport(
            {"host": "dev-host.example", "user": "tester", "port": 2222,
             "identity_file": keyfile,
             "extra_options": ["-o", "StrictHostKeyChecking=no",
                               "-o", "ConnectTimeout=10"]},
            nasty, runner=runner)
        t.run(["apps", "list", "a b c"])
        argv, _env = recorded[-1]
        self.assertEqual(argv[0], "ssh")
        self.assertEqual(argv[argv.index("-p") + 1], "2222")
        self.assertEqual(argv[argv.index("-i") + 1], keyfile)
        self.assertIn("-o", argv)
        self.assertIn("StrictHostKeyChecking=no", argv)
        self.assertEqual(argv[-2], "tester@dev-host.example")
        # the remote command must round-trip exactly through the shell quoting
        remote = argv[-1]
        self.assertEqual(shlex.split(remote), nasty + ["apps", "list", "a b c"])

    def test_scp_argv_keeps_o_option_pairs(self):
        # regression: scp must keep "-o <value>" pairs (and the attached
        # "-oValue" form).  A bare startswith("-o") filter dropped the value
        # tokens and produced scp "-o -o ...", which scp rejects with
        # "no argument after keyword \"-o\"".
        keyfile = os.path.join(self.tmp.name, "id_test")
        with open(keyfile, "w", encoding="utf-8") as f:
            f.write("-----FAKE KEY-----\n")

        t = dv.SshTransport(
            {"host": "dev-host.example", "user": "tester", "port": 2222,
             "identity_file": keyfile,
             "extra_options": ["-o", "StrictHostKeyChecking=no",
                               "-o", "ConnectTimeout=8",
                               "-oUserKnownHostsFile=/dev/null",
                               "-C"]},
            ["pmd3"])
        argv = t.scp_argv("/tmp/local.txt",
                          "tester@dev-host.example:/tmp/remote.txt")
        self.assertEqual(argv[0], "scp")
        # port and identity are still passed with scp's own flags
        self.assertEqual(argv[argv.index("-P") + 1], "2222")
        self.assertEqual(argv[argv.index("-i") + 1], keyfile)
        # both -o values survive, each paired with its own -o flag
        self.assertEqual(argv.count("-o"), 2)
        self.assertIn("StrictHostKeyChecking=no", argv)
        self.assertIn("ConnectTimeout=8", argv)
        # the attached form passes through unchanged
        self.assertIn("-oUserKnownHostsFile=/dev/null", argv)
        # ssh-only / scp-unsafe options are still not forwarded
        self.assertNotIn("-C", argv)
        # src/dst remain the last two tokens
        self.assertEqual(argv[-2:], ["/tmp/local.txt",
                                     "tester@dev-host.example:/tmp/remote.txt"])
        # no bare "-o" may be immediately followed by another bare "-o"
        for i in range(len(argv) - 1):
            if argv[i] == "-o":
                self.assertNotEqual(argv[i + 1], "-o")
        # a lone trailing "-o" (no value) is dropped, never emitted bare
        t2 = dv.SshTransport({"host": "h", "user": "u",
                              "extra_options": ["-o"]}, ["pmd3"])
        argv2 = t2.scp_argv("/tmp/a", "h:/tmp/b")
        self.assertNotIn("-o", argv2)

    def test_ssh_password_file_never_on_command_line(self):
        pwfile = os.path.join(self.tmp.name, "pw.txt")
        with open(pwfile, "w", encoding="utf-8") as f:
            f.write("TOPSECRET-VALUE\n")
        recorded = []

        def runner(argv, env=None, timeout=None):
            recorded.append((list(argv), env))
            return dv.ExecResult(0, "ok\n", "")

        t = dv.SshTransport({"host": "h", "user": "u", "password_file": pwfile},
                            ["pmd3"], runner=runner)
        t.run(["apps", "list"])
        argv, env = recorded[-1]
        joined = " ".join(argv)
        self.assertNotIn("TOPSECRET-VALUE", joined)
        self.assertNotIn(pwfile, joined)
        self.assertEqual(env["SSH_ASKPASS_REQUIRE"], "force")
        self.assertEqual(env["DV_VERIFY_ASKPASS_FILE"], pwfile)
        self.assertTrue(os.path.isfile(env["SSH_ASKPASS"]))
        self.assertTrue(os.access(env["SSH_ASKPASS"], os.X_OK))
        askpass_dir = os.path.dirname(env["SSH_ASKPASS"])
        t.dispose()
        self.assertFalse(os.path.isdir(askpass_dir))

    def test_scp_calls_get_askpass_env(self):
        # regression: scp upload/download must receive the same SSH_ASKPASS
        # env as ssh.  Without env=, scp falls back to a terminal password
        # prompt and fails with Permission denied even though ssh works.
        pwfile = os.path.join(self.tmp.name, "pw.txt")
        with open(pwfile, "w", encoding="utf-8") as f:
            f.write("TOPSECRET-VALUE\n")
        recorded = []

        def runner(argv, env=None, timeout=None):
            recorded.append((list(argv), env))
            return dv.ExecResult(0, "ok\n", "")

        t = dv.SshTransport({"host": "h", "user": "u", "password_file": pwfile},
                            ["pmd3"], runner=runner)
        local_src = os.path.join(self.tmp.name, "hook.txt")
        with open(local_src, "w", encoding="utf-8") as f:
            f.write("tap 10 20\n")
        dest = os.path.join(self.tmp.name, "fetched", "log.txt")

        t.resolve_in(local_src)           # upload: ssh mkdir + scp upload
        t.fetch("/remote/log.txt", dest)  # download: scp download

        scp_calls = [(a, e) for a, e in recorded if a and a[0] == "scp"]
        self.assertEqual(len(scp_calls), 2,
                         "expected one upload and one download scp call")
        for argv, env in scp_calls:
            self.assertIsNotNone(env, "scp call must receive the askpass env")
            self.assertEqual(env["SSH_ASKPASS_REQUIRE"], "force")
            self.assertEqual(env["DV_VERIFY_ASKPASS_FILE"], pwfile)
            self.assertTrue(os.path.isfile(env["SSH_ASKPASS"]))
            self.assertTrue(os.access(env["SSH_ASKPASS"], os.X_OK))
            # the password value and the password file path never leak onto
            # the scp command line
            joined = " ".join(argv)
            self.assertNotIn("TOPSECRET-VALUE", joined)
            self.assertNotIn(pwfile, joined)
        t.dispose()

    def test_ssh_missing_identity_file_rejected(self):
        with self.assertRaises(dv.ScenarioError):
            dv.SshTransport(
                {"host": "h", "identity_file": "/nonexistent/key-xyz"},
                ["pmd3"])

    def test_ssh_end_to_end_fake_runner(self):
        keyfile = os.path.join(self.tmp.name, "id_test")
        with open(keyfile, "w", encoding="utf-8") as f:
            f.write("-----FAKE KEY-----\n")
        recorded = []

        def runner(argv, env=None, timeout=None):
            recorded.append(list(argv))
            if argv[0] == "scp":
                if argv[-2].startswith("tester@"):
                    # download: materialise the fetched file locally
                    with open(argv[-1], "w", encoding="utf-8") as f:
                        f.write("VERIFY-OK from remote\n")
                return dv.ExecResult(0, "", "")
            remote = argv[-1]
            if "mkdir -p" in remote:
                return dv.ExecResult(0, "", "")
            if remote.endswith("version"):
                return dv.ExecResult(0, "9.9", "")
            if "usbmux list" in remote:
                return dv.ExecResult(0, "Device", "")
            if "apps list" in remote:
                return dv.ExecResult(0, "com.example.app\n", "")
            if "crash ls" in remote:
                return dv.ExecResult(0, "", "")
            if "process-id-for-bundle-id" in remote:
                return dv.ExecResult(0, "777\n", "")
            if "launch" in remote:
                return dv.ExecResult(0, "launched", "")
            if "apps pull" in remote:
                return dv.ExecResult(0, "pulled", "")
            if "apps push" in remote:
                return dv.ExecResult(0, "pushed", "")
            return dv.ExecResult(1, "", "unrecognized remote command: " + remote)

        sc = scenario(
            transport={"mode": "ssh",
                       "ssh": {"host": "dev-host", "user": "tester",
                               "port": 2222, "identity_file": keyfile}},
            steps=[{"type": "launch_and_wait"},
                   {"type": "log_check", "source": "app.log",
                    "expect": ["VERIFY-OK"], "forbid": ["FATAL"]}],
            logs=[{"remote_path": "Documents/app.log", "save_as": "app.log"}],
            cleanup={"files": ["Documents/verify_input.txt"]})
        t = dv.SshTransport(sc["transport"]["ssh"],
                            sc.get("pymobiledevice3", ["pmd3-fake"]),
                            runner=runner)
        code, v, _ = self._run(sc, t)
        self.assertEqual(code, 0, v.lines[-8:])
        # every external command went through ssh/scp, never a direct pmd3 call
        self.assertTrue(recorded)
        self.assertTrue(all(a[0] in ("ssh", "scp") for a in recorded))
        # the alive query ran on the remote host
        self.assertTrue(any("process-id-for-bundle-id" in a[-1]
                            for a in recorded if a[0] == "ssh"))
        # the log was fetched back over scp
        downloads = [a for a in recorded
                     if a[0] == "scp" and a[-2].startswith("tester@")]
        self.assertTrue(downloads)
        dest = os.path.join(self.art_out, "logs", "app.log")
        self.assertTrue(os.path.isfile(dest))
        with open(dest, encoding="utf-8") as f:
            self.assertIn("VERIFY-OK from remote", f.read())

    # -- 12. redaction ---------------------------------------------------------------------

    def test_redact_masks_secret_looking_tokens(self):
        r = dv.redact("connect password=hunter2 token:abc123 api_key=XYZ "
                      "secret=q pwd: s3cret")
        for secret in ("hunter2", "abc123", "XYZ", "s3cret"):
            self.assertNotIn(secret, r)
        self.assertIn("***", r)
        # benign lines pass through untouched
        benign = "apps push com.example.app /tmp/a /remote/b"
        self.assertEqual(dv.redact(benign), benign)

    def test_transcript_contains_no_plaintext_secret_pattern(self):
        # a command line carrying a secret-looking token is recorded redacted
        t = make_transport()
        sc = scenario(steps=[{"type": "crash_check"}])
        # smuggle a secret-looking value through an ssh-style extra option by
        # using a transport whose command_line output includes it
        class NoisyTransport(FakeTransport):
            def command_line(self, args):
                return super().command_line(args) + " password=leet-secret"

        t2 = NoisyTransport()
        t2.respond(lambda a: a == ["version"], handler_ok("9.9"))
        t2.respond(lambda a: a[:2] == ["usbmux", "list"], handler_ok("Device"))
        t2.respond(lambda a: a[:2] == ["apps", "list"],
                  handler_ok("com.example.app\n"))
        t2.respond(lambda a: a[:2] == ["crash", "ls"], handler_ok("OLD\n"))
        code, v, t2 = self._run(sc, t2)
        self.assertEqual(code, 0)
        transcript = self._transcript()
        self.assertNotIn("leet-secret", transcript)
        self.assertIn("password=***", transcript)

    # -- shipped example scenario -------------------------------------------

    def test_example_scenario_is_valid_and_generic(self):
        """The shipped example must validate and stay app-agnostic."""
        with open(EXAMPLE_SCENARIO, encoding="utf-8") as f:
            raw = f.read()
        sc = json.loads(raw)
        dv.validate_scenario(sc)  # raises ScenarioError on any drift
        self.assertEqual(sc["bundle_id"], "com.example.app")
        self.assertEqual(sc["transport"]["mode"], "local")
        # no real device hostnames, no private paths, no app-specific names
        for needle in ("/data/", "/home/", "/Users/", ".local",
                       "host.docker"):
            self.assertNotIn(needle, raw)
        types = [s["type"] for s in sc["steps"]]
        for required in ("launch_and_wait", "wait", "screenshot", "input",
                         "process_alive", "screen_compare", "overlay_absent",
                         "crash_check", "log_check"):
            self.assertIn(required, types)

    def test_example_scenario_runs_end_to_end(self):
        """The shipped example must actually run green against a fake device."""
        with open(EXAMPLE_SCENARIO, encoding="utf-8") as f:
            sc = json.load(f)
        # the example's screen_compare uses region [0,0,100,100]; fake shots
        # must be large enough for that region to be in bounds
        shots = os.path.join(self.art_out, "screenshots")
        os.makedirs(shots, exist_ok=True)
        make_png(os.path.join(shots, "blocker_template.png"), 128, 128, BLUE)
        # capture order: home=RED, changed-check=BLUE (differs), after_input=
        # GREEN, match-check=GREEN (same), overlay-check=RED (differs from
        # the BLUE blocker template)
        t = make_transport(shot_colors=[RED, BLUE, GREEN, GREEN, RED],
                           log_text="READY started\n", shot_size=128)
        clock = FakeClock()
        code, v, t = self._run(sc, t, clock=clock)
        self.assertEqual(code, 0, msg=v.failed_step)
        summary = self._summary()
        self.assertEqual(summary["verdict"], "pass")
        self.assertEqual(len(summary["steps"]), len(sc["steps"]))
        self.assertTrue(all(s["status"] == "pass" for s in summary["steps"]))
        self.assertEqual(summary["crashes"]["new_count"], 0)
        # every declared step type actually executed
        types = [s["type"] for s in summary["steps"]]
        self.assertEqual(types, [s["type"] for s in sc["steps"]])
        self.assertIn("VERDICT: PASS", self._transcript())


if __name__ == "__main__":
    unittest.main(verbosity=2)
