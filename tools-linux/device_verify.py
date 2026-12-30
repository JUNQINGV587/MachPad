#!/usr/bin/env python3
"""device_verify.py — reusable on-device regression smoke verification.

Drives an already-installed app on a device through a scenario file: launch it
and wait until alive, inject scripted input through the app-container input
hook, save screenshots, compare the screen against reference images, check for
new crash reports (history excluded) and for expected/forbidden log text, then
clean up only what the scenario declared.

Usage:
    python3 tools-linux/device_verify.py --help
    python3 tools-linux/device_verify.py run --scenario <scenario.json> --artifacts <dir>

Exit codes:
    0  verification passed
    1  verification failed (a step, the crash delta gate or a log check failed)
    2  usage / scenario-file IO error (missing or unparsable scenario file)
    3  self-check failed (invalid scenario schema, pymobiledevice3 missing,
       device unreachable, bundle not installed, crash baseline unavailable)
    4  internal error

Requirements: Python 3.11+ standard library only. Pillow is required for every
screenshot / screen-comparison step; when it is missing the run fails with an
explicit message — it never silently passes and never degrades to a no-op.

Secrets: ssh passwords and keys are never placed on a command line, never read
into this process (password auth goes through an SSH_ASKPASS helper that reads
the password file itself), and every recorded command line is redacted before
it reaches the transcript or the summary.

Scenario schema: see docs/LINUX.md ("Device regression smoke") and the
example in tools-linux/examples/device_walkthrough.example.json. Nothing
device- or app-specific is hard-coded here: bundle id, process name, commands,
timeouts, hook path, actions, crash rules, log paths and the cleanup list all
come from the scenario.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import traceback
import uuid

EXIT_PASS = 0
EXIT_FAIL = 1
EXIT_USAGE = 2
EXIT_SELFCHECK = 3
EXIT_INTERNAL = 4

# --------------------------------------------------------------------------
# errors
# --------------------------------------------------------------------------


class ScenarioError(Exception):
    """The scenario file is invalid (schema violation)."""


class SelfCheckError(Exception):
    """A run precondition failed; the run must not be reported as passed."""


class MissingDependency(Exception):
    """An optional third-party dependency (Pillow) is required but missing."""


class StepFailure(Exception):
    """A single verification step failed. Carries a locatable reason."""

    def __init__(self, reason, artifact=None):
        super().__init__(reason)
        self.reason = reason
        self.artifact = artifact


class TransportMissing(Exception):
    """The external command (pymobiledevice3 / ssh) could not be started."""

    def __init__(self, detail):
        super().__init__(detail)
        self.detail = detail


class TransportTimeout(Exception):
    """An external command exceeded its timeout."""

    def __init__(self, detail):
        super().__init__(detail)
        self.detail = detail


# --------------------------------------------------------------------------
# redaction
# --------------------------------------------------------------------------

_SECRET_RE = re.compile(
    r"(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|"
    r"private[_-]?key)([=:])\s*(\S*)"
)


def redact(text):
    """Mask secret-looking `key=value` / `key:value` tokens in recorded text."""
    return _SECRET_RE.sub(lambda m: f"{m.group(1)}{m.group(2)}***", str(text))


# --------------------------------------------------------------------------
# transport layer
# --------------------------------------------------------------------------


class ExecResult:
    __slots__ = ("exit_code", "stdout", "stderr")

    def __init__(self, exit_code, stdout="", stderr=""):
        self.exit_code = exit_code
        self.stdout = stdout or ""
        self.stderr = stderr or ""

    @property
    def ok(self):
        return self.exit_code == 0

    def tail(self, n=300):
        out = ((self.stdout or "") + (self.stderr or "")).strip()
        return out[-n:] if len(out) > n else out


def _subprocess_runner(argv, env=None, timeout=None):
    """Default runner: subprocess.run. Raises TransportMissing/TransportTimeout."""
    try:
        r = subprocess.run(argv, capture_output=True, text=True,
                           timeout=timeout, env=env)
    except FileNotFoundError as e:
        raise TransportMissing(str(e))
    except subprocess.TimeoutExpired:
        raise TransportTimeout(f"command timed out after {timeout}s")
    return ExecResult(r.returncode, r.stdout, r.stderr)


class LocalTransport:
    """Runs pymobiledevice3 commands directly on this machine."""

    kind = "local"

    def __init__(self, pmd3_argv, runner=None):
        self.pmd3_argv = [str(t) for t in pmd3_argv]
        self.runner = runner or _subprocess_runner

    def describe(self):
        return f"local transport, pymobiledevice3={shlex.join(self.pmd3_argv)}"

    def command_line(self, args):
        return shlex.join(self.pmd3_argv + [str(a) for a in args])

    def run(self, args, timeout=None):
        return self.runner(self.pmd3_argv + [str(a) for a in args], timeout=timeout)

    def resolve_out(self, dest_local):
        """Path a device command should write to; (path, needs_fetch)."""
        return dest_local, False

    def resolve_in(self, local_path):
        """Path a device command should read from (already local)."""
        return local_path

    def fetch(self, remote_path, dest_local):
        shutil.copyfile(remote_path, dest_local)

    def dispose(self):
        pass


class SshTransport:
    """Runs pymobiledevice3 commands on a remote host that has the device.

    Every remote command is passed to ssh as ONE already-quoted command string
    (shlex.join), so argument escaping is done once, correctly, for the remote
    POSIX shell. Files are staged/fetched with scp. Password authentication,
    when configured, goes through an SSH_ASKPASS helper script generated in a
    private temp dir; the password file itself is never read by this process
    and its path never appears on a command line.
    """

    kind = "ssh"

    def __init__(self, cfg, pmd3_argv, runner=None, run_tag=None):
        if not isinstance(cfg, dict):
            raise ScenarioError("transport.ssh must be an object")
        host = cfg.get("host")
        if not isinstance(host, str) or not host.strip():
            raise ScenarioError("transport.ssh.host must be a non-empty string")
        self.host = host.strip()
        self.user = str(cfg.get("user") or "")
        try:
            self.port = int(cfg.get("port", 22) or 22)
        except (TypeError, ValueError):
            raise ScenarioError("transport.ssh.port must be an integer")
        if not (0 < self.port < 65536):
            raise ScenarioError("transport.ssh.port must be in 1..65535")
        self.identity_file = cfg.get("identity_file")
        if self.identity_file and not os.path.isfile(self.identity_file):
            raise ScenarioError(
                f"transport.ssh.identity_file not found: {self.identity_file}")
        self.password_file = cfg.get("password_file")
        if self.password_file and not os.path.isfile(self.password_file):
            raise ScenarioError(
                f"transport.ssh.password_file not found: {self.password_file}")
        extra = cfg.get("extra_options", [])
        if not isinstance(extra, list) or not all(isinstance(o, str) for o in extra):
            raise ScenarioError("transport.ssh.extra_options must be a list of strings")
        self.extra_options = list(extra)
        self.remote_scratch = str(cfg.get("remote_scratch") or
                                  "/tmp/device-verify-scratch")
        self.pmd3_argv = [str(t) for t in pmd3_argv]
        self.runner = runner or _subprocess_runner
        self.run_tag = run_tag or uuid.uuid4().hex[:8]
        self._askpass_dir = None
        self._askpass_path = None
        self._scratch_ready = False

    @property
    def target(self):
        return f"{self.user}@{self.host}" if self.user else self.host

    def _ensure_askpass(self):
        if self.password_file and self._askpass_path is None:
            self._askpass_dir = tempfile.mkdtemp(prefix="device-verify-askpass-")
            self._askpass_path = os.path.join(self._askpass_dir, "askpass.sh")
            with open(self._askpass_path, "w") as f:
                f.write('#!/bin/sh\ncat "$DV_VERIFY_ASKPASS_FILE"\n')
            os.chmod(self._askpass_path, 0o700)
        return self._askpass_path

    def _env(self):
        env = dict(os.environ)
        if self.password_file:
            env["SSH_ASKPASS"] = self._ensure_askpass()
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DV_VERIFY_ASKPASS_FILE"] = self.password_file
            env.setdefault("DISPLAY", ":0")
        return env

    def ssh_argv(self, remote_command):
        argv = ["ssh"]
        if self.port != 22:
            argv += ["-p", str(self.port)]
        if self.identity_file:
            argv += ["-i", self.identity_file]
        argv += self.extra_options
        argv += [self.target, remote_command]
        return argv

    def scp_argv(self, src, dst):
        argv = ["scp"]
        if self.port != 22:
            argv += ["-P", str(self.port)]
        if self.identity_file:
            argv += ["-i", self.identity_file]
        argv += self._scp_extra_options()
        argv += [src, dst]
        return argv

    def _scp_extra_options(self):
        """Keep the ``-o`` family of ssh options for scp, with values intact.

        ``extra_options`` may carry ``-o <key=value>`` as two tokens or the
        attached ``-o<key=value>`` form.  scp needs the value token too, so a
        bare ``o.startswith("-o")`` filter would drop the values and emit
        ``scp -o -o ...``, which scp rejects with ``no argument after keyword
        "-o"``.  Pair a bare ``-o`` with the token that follows it, pass the
        attached form through unchanged, and omit other (ssh-only or
        scp-unsafe) options exactly as before.
        """
        opts = self.extra_options
        out = []
        i = 0
        while i < len(opts):
            o = opts[i]
            if o == "-o" and i + 1 < len(opts):
                out.append("-o")
                out.append(opts[i + 1])
                i += 2
            elif o.startswith("-o") and len(o) > 2:
                out.append(o)          # attached form, e.g. -oConnectTimeout=8
                i += 1
            else:
                i += 1                 # lone trailing -o, or scp-unsafe option
        return out

    def describe(self):
        parts = [f"ssh transport, target={self.target}"]
        if self.port != 22:
            parts.append(f"port={self.port}")
        if self.identity_file:
            parts.append(f"identity_file={self.identity_file}")
        if self.password_file:
            parts.append(
                f"password_file={self.password_file} (contents never read)")
        parts.append(f"remote_scratch={self.remote_scratch}")
        return ", ".join(parts)

    def command_line(self, args):
        remote_command = shlex.join(self.pmd3_argv + [str(a) for a in args])
        return shlex.join(self.ssh_argv(remote_command))

    def run(self, args, timeout=None):
        remote_command = shlex.join(self.pmd3_argv + [str(a) for a in args])
        return self.runner(self.ssh_argv(remote_command),
                           env=self._env(), timeout=timeout)

    def _scratch_path(self, name):
        safe = re.sub(r"[^A-Za-z0-9._-]", "_", name)
        return f"{self.remote_scratch.rstrip('/')}/{self.run_tag}_{safe}"

    def _ensure_scratch(self):
        if not self._scratch_ready:
            cmd = shlex.join(["mkdir", "-p", self.remote_scratch])
            r = self.runner(self.ssh_argv(cmd), env=self._env(), timeout=30)
            if not r.ok:
                raise SelfCheckError(
                    f"cannot create remote scratch dir {self.remote_scratch}: "
                    f"exit={r.exit_code} tail={r.tail()}")
            self._scratch_ready = True

    def resolve_in(self, local_path):
        """Upload a local file to the remote scratch; return the remote path."""
        self._ensure_scratch()
        remote = self._scratch_path(os.path.basename(local_path))
        r = self.runner(self.scp_argv(local_path, f"{self.target}:{remote}"),
                        env=self._env(), timeout=120)
        if not r.ok:
            raise TransportMissing(
                f"scp upload of {os.path.basename(local_path)} failed "
                f"(exit={r.exit_code}): {r.tail()}")
        return remote

    def resolve_out(self, dest_local):
        """Remote path a device command should write to; (path, needs_fetch)."""
        self._ensure_scratch()
        return self._scratch_path(os.path.basename(dest_local)), True

    def fetch(self, remote_path, dest_local):
        os.makedirs(os.path.dirname(os.path.abspath(dest_local)), exist_ok=True)
        r = self.runner(self.scp_argv(f"{self.target}:{remote_path}", dest_local),
                        env=self._env(), timeout=300)
        if not r.ok:
            raise TransportMissing(
                f"scp download of {remote_path} failed "
                f"(exit={r.exit_code}): {r.tail()}")

    def dispose(self):
        if self._askpass_dir:
            shutil.rmtree(self._askpass_dir, ignore_errors=True)
            self._askpass_dir = None
            self._askpass_path = None


def build_transport(scenario):
    pmd3 = scenario.get("pymobiledevice3", ["pymobiledevice3"])
    tr = scenario.get("transport", {"mode": "local"})
    mode = tr.get("mode", "local")
    if mode == "ssh":
        return SshTransport(tr.get("ssh"), pmd3)
    return LocalTransport(pmd3)


# --------------------------------------------------------------------------
# Pillow (optional dependency, hard requirement for screen steps)
# --------------------------------------------------------------------------


def load_pillow():
    """Return (PIL.Image, PIL.ImageChops); raise MissingDependency if absent."""
    try:
        import PIL.Image
        import PIL.ImageChops
    except ImportError as e:
        raise MissingDependency(
            "Pillow is required for screenshot and screen-comparison steps; "
            "install it with 'python3 -m pip install Pillow'. The run fails "
            "here explicitly instead of skipping the check. "
            f"(import error: {e})")
    return PIL.Image, PIL.ImageChops


def compare_images(path_a, path_b, region=None, pixel_tolerance=24,
                   pillow_loader=None):
    """Fraction of differing pixels (0.0..1.0) between two images, or None when
    their sizes differ.

    Comparison is on 8-bit grayscale luminance: a pixel counts as different
    when its absolute luminance difference exceeds `pixel_tolerance`. `region`
    is [x, y, w, h] applied identically to both images; out-of-bounds regions
    raise StepFailure.
    """
    loader = pillow_loader or load_pillow
    Image, ImageChops = loader()
    a = Image.open(path_a)
    a.load()
    b = Image.open(path_b)
    b.load()
    if region:
        x, y, w, h = region
        for img, name in ((a, path_a), (b, path_b)):
            iw, ih = img.size
            if x < 0 or y < 0 or w <= 0 or h <= 0 or x + w > iw or y + h > ih:
                raise StepFailure(
                    f"region {region} out of bounds for {name} (size {iw}x{ih})")
        a = a.crop((x, y, x + w, y + h))
        b = b.crop((x, y, x + w, y + h))
    if a.size != b.size:
        return None
    diff = ImageChops.difference(a.convert("L"), b.convert("L"))
    hist = diff.histogram()
    total = a.size[0] * a.size[1]
    if not total:
        return 0.0
    changed = sum(hist[pixel_tolerance + 1:])
    return changed / total


# --------------------------------------------------------------------------
# scenario validation
# --------------------------------------------------------------------------

TOP_KEYS = {
    "transport", "pymobiledevice3", "bundle_id", "process_name", "launch",
    "self_check", "timeouts", "input_hook", "steps", "logs", "crash_rules",
    "crash_pull_reports", "crash_pull_argv_template", "screenshot_argv_template",
    "cleanup",
}

STEP_PARAM_KEYS = {
    "launch_and_wait": set(),
    "wait": {"seconds"},
    "screenshot": {"name", "argv_template"},
    "input": {"text", "clear_first"},
    "process_alive": {"expect_alive"},
    "screen_compare": {"reference", "mode", "region", "max_diff_ratio",
                       "min_diff_ratio", "pixel_tolerance", "name",
                       "argv_template"},
    "overlay_absent": {"reference", "region", "max_diff_ratio",
                       "pixel_tolerance", "name", "argv_template"},
    "crash_check": set(),
    "log_check": {"source", "remote_path", "expect", "forbid"},
}

GLOBAL_PLACEHOLDERS = {"bundle_id", "process_name"}
PATH_PLACEHOLDERS = GLOBAL_PLACEHOLDERS | {"path"}
LOG_PLACEHOLDERS = GLOBAL_PLACEHOLDERS | {"remote", "local"}
CRASH_PULL_PLACEHOLDERS = {"out_dir", "name", "bundle_id"}


def _require_str(d, key, where):
    v = d.get(key)
    if not isinstance(v, str) or not v.strip():
        raise ScenarioError(f"{where}: '{key}' must be a non-empty string")
    return v


def _require_number(d, key, where, minimum=0.0, maximum=None):
    v = d.get(key)
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        raise ScenarioError(f"{where}: '{key}' must be a number")
    if v < minimum or (maximum is not None and v > maximum):
        rng = f"{minimum}..{maximum}" if maximum is not None else f">={minimum}"
        raise ScenarioError(f"{where}: '{key}' must be in {rng}, got {v}")
    return float(v)


def _require_str_list(d, key, where, allowed_placeholders=None, required=True):
    v = d.get(key)
    if v is None:
        if required:
            raise ScenarioError(f"{where}: '{key}' is required")
        return None
    if not isinstance(v, list) or not v or not all(
            isinstance(t, str) and t for t in v):
        raise ScenarioError(
            f"{where}: '{key}' must be a non-empty list of strings")
    if allowed_placeholders is not None:
        for tok in v:
            for m in re.finditer(r"\{([A-Za-z0-9_]+)\}", tok):
                if m.group(1) not in allowed_placeholders:
                    raise ScenarioError(
                        f"{where}: '{key}' token {tok!r} uses unknown "
                        f"placeholder {{{m.group(1)}}} (allowed: "
                        f"{sorted(allowed_placeholders)})")
    return list(v)


def _validate_step(st, where):
    if not isinstance(st, dict):
        raise ScenarioError(f"{where}: step must be an object")
    typ = st.get("type")
    if typ not in STEP_PARAM_KEYS:
        raise ScenarioError(
            f"{where}: unknown step type {typ!r} (known: "
            f"{sorted(STEP_PARAM_KEYS)})")
    unknown = set(st) - {"type"} - STEP_PARAM_KEYS[typ]
    if unknown:
        raise ScenarioError(f"{where}: unknown parameter(s) {sorted(unknown)} "
                            f"for step type {typ!r}")
    if typ == "wait":
        _require_number(st, "seconds", where, minimum=0.0)
    elif typ == "screenshot":
        _require_str(st, "name", where)
        _require_str_list(st, "argv_template", where, PATH_PLACEHOLDERS,
                          required=False)
    elif typ == "input":
        if "text" in st and not isinstance(st["text"], str):
            raise ScenarioError(f"{where}: 'text' must be a string")
        if "clear_first" in st and not isinstance(st["clear_first"], bool):
            raise ScenarioError(f"{where}: 'clear_first' must be a boolean")
    elif typ == "process_alive":
        if "expect_alive" in st and not isinstance(st["expect_alive"], bool):
            raise ScenarioError(f"{where}: 'expect_alive' must be a boolean")
    elif typ in ("screen_compare", "overlay_absent"):
        _require_str(st, "reference", where)
        if "region" in st:
            r = st["region"]
            if (not isinstance(r, list) or len(r) != 4
                    or not all(isinstance(n, (int, float))
                               and not isinstance(n, bool) for n in r)):
                raise ScenarioError(
                    f"{where}: 'region' must be [x, y, w, h] numbers")
        if "mode" in st and st["mode"] not in ("match", "changed"):
            raise ScenarioError(f"{where}: 'mode' must be 'match' or 'changed'")
        for key, dflt in (("max_diff_ratio", 0.05), ("min_diff_ratio", 0.01),
                          ("pixel_tolerance", 24)):
            if key in st:
                if isinstance(st[key], bool) or not isinstance(st[key], (int, float)):
                    raise ScenarioError(f"{where}: '{key}' must be a number")
        if "pixel_tolerance" in st and not (0 <= st["pixel_tolerance"] <= 255):
            raise ScenarioError(f"{where}: 'pixel_tolerance' must be 0..255")
        if "argv_template" in st:
            _require_str_list(st, "argv_template", where, PATH_PLACEHOLDERS,
                              required=False)
    elif typ == "log_check":
        if not st.get("source") and not st.get("remote_path"):
            raise ScenarioError(
                f"{where}: log_check needs 'source' (a logs[].save_as) or "
                f"'remote_path'")
        for key in ("expect", "forbid"):
            if key in st:
                v = st[key]
                if not isinstance(v, list) or not all(
                        isinstance(t, str) for t in v):
                    raise ScenarioError(f"{where}: '{key}' must be a list of strings")
        if not st.get("expect") and not st.get("forbid"):
            raise ScenarioError(
                f"{where}: log_check needs non-empty 'expect' and/or 'forbid'")


def validate_scenario(sc):
    """Validate the scenario structure; raise ScenarioError with a precise
    message on the first problem. Returns the scenario unchanged."""
    if not isinstance(sc, dict):
        raise ScenarioError("scenario must be a JSON object")
    unknown = set(sc) - TOP_KEYS
    if unknown:
        raise ScenarioError(f"unknown scenario keys: {sorted(unknown)}")
    _require_str(sc, "bundle_id", "scenario")

    _require_str_list(sc, "pymobiledevice3", "scenario", required=False) \
        if "pymobiledevice3" in sc else None
    if "pymobiledevice3" in sc:
        pmd3 = sc["pymobiledevice3"]
        if not isinstance(pmd3, list) or not pmd3 or not all(
                isinstance(t, str) and t for t in pmd3):
            raise ScenarioError(
                "'pymobiledevice3' must be a non-empty list of strings")

    if "process_name" in sc and not isinstance(sc["process_name"], str):
        raise ScenarioError("'process_name' must be a string")

    tr = sc.get("transport", {"mode": "local"})
    if not isinstance(tr, dict):
        raise ScenarioError("'transport' must be an object")
    unknown_tr = set(tr) - {"mode", "ssh"}
    if unknown_tr:
        raise ScenarioError(f"unknown transport keys: {sorted(unknown_tr)}")
    mode = tr.get("mode", "local")
    if mode not in ("local", "ssh"):
        raise ScenarioError("transport.mode must be 'local' or 'ssh'")
    if mode == "ssh":
        ssh = tr.get("ssh")
        if not isinstance(ssh, dict):
            raise ScenarioError("transport.mode='ssh' requires 'transport.ssh'")
        unknown_ssh = set(ssh) - {"host", "user", "port", "identity_file",
                                  "password_file", "extra_options",
                                  "remote_scratch"}
        if unknown_ssh:
            raise ScenarioError(
                f"unknown transport.ssh keys: {sorted(unknown_ssh)}")
        _require_str(ssh, "host", "transport.ssh")
        if "user" in ssh and not isinstance(ssh["user"], str):
            raise ScenarioError("transport.ssh.user must be a string")
        if "port" in ssh:
            p = ssh["port"]
            if isinstance(p, bool) or not isinstance(p, int) or not (0 < p < 65536):
                raise ScenarioError("transport.ssh.port must be 1..65535")
        for key in ("identity_file", "password_file"):
            if key in ssh and not isinstance(ssh[key], str):
                raise ScenarioError(f"transport.ssh.{key} must be a string")
        if "extra_options" in ssh:
            eo = ssh["extra_options"]
            if not isinstance(eo, list) or not all(isinstance(o, str) for o in eo):
                raise ScenarioError(
                    "transport.ssh.extra_options must be a list of strings")
        if "remote_scratch" in ssh and not isinstance(ssh["remote_scratch"], str):
            raise ScenarioError("transport.ssh.remote_scratch must be a string")
    elif "ssh" in tr:
        raise ScenarioError("'transport.ssh' is only valid with mode='ssh'")

    launch = sc.get("launch", {})
    if not isinstance(launch, dict):
        raise ScenarioError("'launch' must be an object")
    unknown_launch = set(launch) - {"argv_template", "timeout_s"}
    if unknown_launch:
        raise ScenarioError(f"unknown launch keys: {sorted(unknown_launch)}")
    if "argv_template" in launch:
        _require_str_list(launch, "argv_template", "launch", GLOBAL_PLACEHOLDERS,
                          required=False)
    if "timeout_s" in launch:
        _require_number(launch, "timeout_s", "launch", minimum=0.1)

    chk = sc.get("self_check", {})
    if not isinstance(chk, dict):
        raise ScenarioError("'self_check' must be an object")
    unknown_chk = set(chk) - {"version_argv", "device_argv",
                              "installed_apps_argv", "crash_list_argv"}
    if unknown_chk:
        raise ScenarioError(f"unknown self_check keys: {sorted(unknown_chk)}")
    for key in ("version_argv", "device_argv", "installed_apps_argv",
                "crash_list_argv"):
        if key in chk:
            _require_str_list(chk, key, "self_check", GLOBAL_PLACEHOLDERS,
                              required=False)

    timeouts = sc.get("timeouts", {})
    if not isinstance(timeouts, dict):
        raise ScenarioError("'timeouts' must be an object")
    unknown_to = set(timeouts) - {"initial_s", "total_s", "per_command_s",
                                  "poll_s"}
    if unknown_to:
        raise ScenarioError(f"unknown timeouts keys: {sorted(unknown_to)}")
    for key in ("initial_s", "total_s", "per_command_s", "poll_s"):
        if key in timeouts:
            _require_number(timeouts, key, "timeouts", minimum=0.1)

    ih = sc.get("input_hook")
    if ih is not None:
        if not isinstance(ih, dict):
            raise ScenarioError("'input_hook' must be an object")
        unknown_ih = set(ih) - {"path", "clear_first", "actions"}
        if unknown_ih:
            raise ScenarioError(f"unknown input_hook keys: {sorted(unknown_ih)}")
        _require_str(ih, "path", "input_hook")
        if "clear_first" in ih and not isinstance(ih["clear_first"], bool):
            raise ScenarioError("input_hook.clear_first must be a boolean")
        if "actions" in ih:
            acts = ih["actions"]
            if not isinstance(acts, list) or not all(
                    isinstance(a, str) and a.strip() for a in acts):
                raise ScenarioError(
                    "input_hook.actions must be a list of non-empty strings")

    steps = sc.get("steps")
    if not isinstance(steps, list) or not steps:
        raise ScenarioError("'steps' must be a non-empty list")
    for i, st in enumerate(steps, 1):
        _validate_step(st, f"step {i}")
    if "screenshot_argv_template" in sc:
        _require_str_list(sc, "screenshot_argv_template", "scenario",
                          PATH_PLACEHOLDERS, required=False)

    logs = sc.get("logs", [])
    if not isinstance(logs, list):
        raise ScenarioError("'logs' must be a list")
    seen_save_as = set()
    for i, entry in enumerate(logs, 1):
        where = f"logs[{i}]"
        if not isinstance(entry, dict):
            raise ScenarioError(f"{where}: must be an object")
        unknown_logs = set(entry) - {"remote_path", "save_as", "argv_template"}
        if unknown_logs:
            raise ScenarioError(f"unknown {where} keys: {sorted(unknown_logs)}")
        _require_str(entry, "remote_path", where)
        save_as = _require_str(entry, "save_as", where)
        if save_as in seen_save_as:
            raise ScenarioError(f"{where}: duplicate save_as '{save_as}'")
        seen_save_as.add(save_as)
        if "argv_template" in entry:
            _require_str_list(entry, "argv_template", where, LOG_PLACEHOLDERS,
                              required=False)

    cr = sc.get("crash_rules", {})
    if not isinstance(cr, dict):
        raise ScenarioError("'crash_rules' must be an object")
    unknown_cr = set(cr) - {"patterns"}
    if unknown_cr:
        raise ScenarioError(f"unknown crash_rules keys: {sorted(unknown_cr)}")
    patterns = cr.get("patterns", [])
    if not isinstance(patterns, list) or not all(
            isinstance(p, str) for p in patterns):
        raise ScenarioError("crash_rules.patterns must be a list of strings")
    compiled = []
    for p in patterns:
        try:
            compiled.append(re.compile(p))
        except re.error as e:
            raise ScenarioError(f"crash_rules.patterns: bad regex {p!r}: {e}")
    sc["_compiled_crash_patterns"] = compiled  # internal, stripped later

    if "crash_pull_reports" in sc and not isinstance(
            sc["crash_pull_reports"], bool):
        raise ScenarioError("crash_pull_reports must be a boolean")
    if "crash_pull_argv_template" in sc:
        _require_str_list(sc, "crash_pull_argv_template", "scenario",
                          CRASH_PULL_PLACEHOLDERS, required=False)

    cleanup = sc.get("cleanup", {})
    if not isinstance(cleanup, dict):
        raise ScenarioError("'cleanup' must be an object")
    unknown_cl = set(cleanup) - {"files", "stop_process"}
    if unknown_cl:
        raise ScenarioError(f"unknown cleanup keys: {sorted(unknown_cl)}")
    files = cleanup.get("files", [])
    if not isinstance(files, list) or not all(
            isinstance(f, str) and f.strip() for f in files):
        raise ScenarioError(
            "cleanup.files must be a list of non-empty container-relative paths")
    if "stop_process" in cleanup and not isinstance(cleanup["stop_process"], bool):
        raise ScenarioError("cleanup.stop_process must be a boolean")
    if cleanup.get("stop_process") and not sc.get("process_name"):
        raise ScenarioError(
            "cleanup.stop_process=true requires a top-level 'process_name'")

    # input steps without explicit text consume input_hook.actions in order
    if any(s.get("type") == "input" and not s.get("text") for s in steps):
        ih2 = sc.get("input_hook") or {}
        if not ih2.get("actions"):
            raise ScenarioError(
                "an 'input' step without 'text' needs input_hook.actions")
    return sc


# --------------------------------------------------------------------------
# placeholder expansion
# --------------------------------------------------------------------------


def expand(template, mapping):
    out = []
    for tok in template:
        for k, v in mapping.items():
            tok = tok.replace("{" + k + "}", str(v))
        out.append(tok)
    return out


# --------------------------------------------------------------------------
# the verifier
# --------------------------------------------------------------------------


class Verifier:
    """Runs one scenario against one transport and writes all artifacts."""

    def __init__(self, scenario, artifacts_dir, transport,
                 sleeper=time.sleep, monotonic=time.monotonic,
                 pillow_loader=None):
        self.sc = scenario
        self.artifacts = os.path.abspath(artifacts_dir)
        self.t = transport
        self.sleeper = sleeper
        self.monotonic = monotonic
        self.pillow_loader = pillow_loader or load_pillow
        self._pillow = None

        to = scenario.get("timeouts", {})
        self.initial_s = float(to.get("initial_s", 120))
        self.total_s = float(to.get("total_s", 900))
        self.per_command_s = float(to.get("per_command_s", 120))
        self.poll_s = float(to.get("poll_s", 2))

        self.start = self.monotonic()
        self.wall_start = time.strftime("%Y-%m-%dT%H:%M:%S")
        self.lines = []
        self.commands_run = 0
        self.step_results = []
        self.failed_step = None
        self.self_check_error = None
        self.internal_error = None
        self.crash_baseline = None
        self.crash_summary = None
        self.cleanup_errors = []
        self._cleaned = False
        self._summary_written = False
        self._transcript_path = os.path.join(self.artifacts, "transcript.log")
        self._transcript_fp = None
        self._staging_dir = None
        self._hook_buffer = []
        self._hook_action_idx = 0
        self._hook_pushed_ever = False
        self._fetched_logs = set()
        self.exit_code = EXIT_PASS

    # -- transcript ---------------------------------------------------------

    def log(self, msg):
        line = f"[{time.strftime('%Y-%m-%dT%H:%M:%S')}] {redact(msg)}"
        self.lines.append(line)
        if self._transcript_fp is not None:
            self._transcript_fp.write(line + "\n")
            self._transcript_fp.flush()
        print(line)

    # -- timing -------------------------------------------------------------

    def _remaining(self):
        return self.total_s - (self.monotonic() - self.start)

    def _check_total(self, where):
        if self._remaining() <= 0:
            raise StepFailure(
                f"total timeout exceeded ({self.total_s:g}s) before {where}")

    # -- command execution (transcript-logged) -------------------------------

    def run_cmd(self, args, timeout=None, what=""):
        self._check_total(what or "command")
        to = self.per_command_s if timeout is None else float(timeout)
        to = min(to, max(0.1, self._remaining()))
        cmd_line = self.t.command_line(args)
        self.log(f"CMD: {cmd_line}")
        try:
            r = self.t.run(args, timeout=to)
        except TransportTimeout:
            raise StepFailure(
                f"command timed out ({to:g}s): {cmd_line}")
        self.commands_run += 1
        self.log(f"     exit={r.exit_code} tail={r.tail()!r}")
        return r

    def _placeholder_map(self):
        return {"bundle_id": self.sc["bundle_id"],
                "process_name": self.sc.get("process_name", "")}

    # -- pillow ---------------------------------------------------------------

    def _pillow_mods(self):
        if self._pillow is None:
            self._pillow = self.pillow_loader()  # raises MissingDependency
        return self._pillow

    # -- self-check -----------------------------------------------------------

    def self_check(self):
        chk = self.sc.get("self_check", {})
        # 1. pymobiledevice3 available
        try:
            r = self.run_cmd(chk.get("version_argv", ["version"]),
                         what="self-check pymobiledevice3 availability")
        except (TransportMissing, TransportTimeout, StepFailure) as e:
            raise SelfCheckError(
                f"pymobiledevice3 not available: {e}")
        if not r.ok:
            raise SelfCheckError(
                f"pymobiledevice3 not usable: exit={r.exit_code} "
                f"tail={r.tail()}")
        # 2. device reachable
        dev_argv = chk.get("device_argv", ["usbmux", "list"])
        try:
            r = self.run_cmd(dev_argv, what="self-check device reachability")
        except (TransportMissing, TransportTimeout, StepFailure) as e:
            raise SelfCheckError(f"device reachability check failed: {e}")
        if not r.ok:
            raise SelfCheckError(
                f"device not reachable: exit={r.exit_code} tail={r.tail()}")
        # 3. bundle installed
        apps_argv = chk.get("installed_apps_argv", ["apps", "list"])
        try:
            r = self.run_cmd(apps_argv, what="self-check installed apps")
        except (TransportMissing, TransportTimeout, StepFailure) as e:
            raise SelfCheckError(f"installed-apps check failed: {e}")
        if not r.ok:
            raise SelfCheckError(
                f"cannot list installed apps: exit={r.exit_code} "
                f"tail={r.tail()}")
        if self.sc["bundle_id"] not in r.stdout:
            raise SelfCheckError(
                f"bundle '{self.sc['bundle_id']}' is not installed on the "
                f"device (checked via {shlex.join(apps_argv)})")
        # 4. crash baseline (history must be recorded before launch)
        crash_argv = chk.get("crash_list_argv", ["crash", "ls"])
        try:
            r = self.run_cmd(crash_argv, what="self-check crash baseline")
        except (TransportMissing, TransportTimeout, StepFailure) as e:
            raise SelfCheckError(
                f"cannot record crash baseline: {e}")
        if not r.ok:
            raise SelfCheckError(
                f"cannot record crash baseline (crash list failed): "
                f"exit={r.exit_code} tail={r.tail()}")
        self.crash_baseline = [ln.strip() for ln in r.stdout.splitlines()
                               if ln.strip()]
        os.makedirs(self.artifacts, exist_ok=True)
        with open(os.path.join(self.artifacts, "crash_baseline.txt"), "w") as f:
            f.write("\n".join(self.crash_baseline) +
                    ("\n" if self.crash_baseline else ""))
        self.log(f"     crash baseline recorded: {len(self.crash_baseline)} "
                 f"pre-existing report(s)")

    # -- crash delta ------------------------------------------------------------

    def _crash_delta(self):
        chk = self.sc.get("self_check", {})
        crash_argv = chk.get("crash_list_argv", ["crash", "ls"])
        r = self.run_cmd(crash_argv, what="crash list")
        if not r.ok:
            raise StepFailure(
                f"crash list failed: exit={r.exit_code} tail={r.tail()}")
        current = [ln.strip() for ln in r.stdout.splitlines() if ln.strip()]
        baseline = set(self.crash_baseline or [])
        new = [ln for ln in current if ln not in baseline]
        patterns = self.sc.get("_compiled_crash_patterns", [])
        if patterns:
            matched = [ln for ln in new if any(p.search(ln) for p in patterns)]
        else:
            matched = list(new)
        return new, matched

    def _write_crash_new(self, new, matched):
        os.makedirs(self.artifacts, exist_ok=True)
        path = os.path.join(self.artifacts, "crash_new.txt")
        with open(path, "w") as f:
            f.write(f"# new crash reports (baseline excluded): {len(new)}\n")
            for ln in new:
                f.write(("MATCH " if ln in matched else "      ") + ln + "\n")
        self.crash_summary = {
            "baseline_count": len(self.crash_baseline or []),
            "new_count": len(new),
            "new": new,
            "matched": matched,
        }
        return path

    def _pull_crash_reports(self, new):
        out_dir = os.path.join(self.artifacts, "crashes")
        os.makedirs(out_dir, exist_ok=True)
        tmpl = self.sc.get("crash_pull_argv_template",
                           ["crash", "pull", "{out_dir}", "{name}"])
        for ln in new:
            name = ln.split()[-1] if ln.split() else ln
            args = expand(tmpl, {"out_dir": out_dir, "name": name,
                                 "bundle_id": self.sc["bundle_id"]})
            try:
                self.run_cmd(args, what=f"crash report pull '{name}'")
            except (StepFailure, TransportMissing, TransportTimeout) as e:
                self.log(f"     crash report pull failed (non-fatal): {e}")

    # -- steps --------------------------------------------------------------------

    def _run_steps(self):
        steps = self.sc["steps"]
        for idx, st in enumerate(steps, 1):
            if self.failed_step is not None:
                self.step_results.append({
                    "index": idx, "type": st["type"], "status": "not_run",
                    "reason": f"aborted: step {self.failed_step['index']} failed",
                })
                self.log(f"--- STEP {idx}/{len(steps)}: {st['type']} "
                         f"NOT RUN (aborted after earlier failure)")
                continue
            label = st.get("name") or st.get("source") or ""
            self.log(f"--- STEP {idx}/{len(steps)}: {st['type']}"
                     + (f" [{label}]" if label else ""))
            try:
                getattr(self, "step_" + st["type"])(st, idx)
                self.step_results.append(
                    {"index": idx, "type": st["type"], "status": "pass"})
                self.log(f"STEP {idx} PASS")
            except (StepFailure, MissingDependency, TransportMissing,
                    TransportTimeout) as e:
                reason = getattr(e, "reason", None) or str(e)
                artifact = getattr(e, "artifact", None)
                self.failed_step = {"index": idx, "type": st["type"],
                                    "reason": reason, "artifact": artifact}
                self.step_results.append({
                    "index": idx, "type": st["type"], "status": "fail",
                    "reason": reason, "artifact": artifact,
                })
                self.exit_code = EXIT_FAIL
                self.log(f"STEP {idx} FAIL: {reason}"
                         + (f" | artifact: {artifact}" if artifact else ""))

    def _query_pid(self):
        args = expand(["developer", "dvt", "process-id-for-bundle-id",
                       "{bundle_id}"], self._placeholder_map())
        r = self.run_cmd(args, what="process alive query")
        if r.ok and r.stdout.strip():
            m = re.search(r"\d+", r.stdout)
            if m:
                return m.group(0)
        return None

    def step_launch_and_wait(self, st, idx):
        launch = self.sc.get("launch", {})
        tmpl = launch.get("argv_template",
                          ["developer", "dvt", "launch", "--stream",
                           "{bundle_id}"])
        args = expand(tmpl, self._placeholder_map())
        to = launch.get("timeout_s")
        r = self.run_cmd(args, timeout=to, what=f"step {idx} launch")
        if not r.ok:
            raise StepFailure(
                f"launch command failed exit={r.exit_code}: {r.tail()}",
                artifact=self._transcript_path)
        deadline = self.monotonic() + self.initial_s
        pid = None
        while True:
            self._check_total(f"step {idx} alive polling")
            pid = self._query_pid()
            if pid:
                break
            now = self.monotonic()
            if now >= deadline:
                break
            self.sleeper(min(self.poll_s, max(0.0, deadline - now)))
        if not pid:
            raise StepFailure(
                f"app not alive within initial timeout ({self.initial_s:g}s) "
                f"after launch",
                artifact=self._transcript_path)
        self.log(f"     app alive, pid={pid}")

    def step_wait(self, st, idx):
        secs = float(st["seconds"])
        remaining = self._remaining()
        if secs > remaining:
            raise StepFailure(
                f"step {idx} wait needs {secs:g}s but the total timeout "
                f"leaves only {remaining:.1f}s")
        self.sleeper(secs)

    def _capture_screenshot(self, name, idx, argv_template=None):
        local = os.path.join(self.artifacts, "screenshots", f"{name}.png")
        os.makedirs(os.path.dirname(local), exist_ok=True)
        tmpl = (argv_template
                or self.sc.get("screenshot_argv_template",
                               ["developer", "dvt", "screenshot", "{path}"]))
        cmd_path, needs_fetch = self.t.resolve_out(local)
        args = expand(tmpl, {**self._placeholder_map(), "path": cmd_path})
        r = self.run_cmd(args, what=f"step {idx} screenshot '{name}'")
        if not r.ok:
            raise StepFailure(
                f"screenshot command failed exit={r.exit_code}: {r.tail()}",
                artifact=self._transcript_path)
        if needs_fetch:
            self.t.fetch(cmd_path, local)
        if not os.path.isfile(local) or os.path.getsize(local) == 0:
            raise StepFailure(
                f"screenshot file missing or empty after command: {local}",
                artifact=local)
        # a saved screenshot must be a real, readable image (Pillow is the
        # documented screen toolchain; missing Pillow fails here explicitly)
        Image, _ = self._pillow_mods()
        try:
            img = Image.open(local)
            img.load()
        except Exception as e:
            raise StepFailure(
                f"screenshot is not a readable image: {local}: {e}",
                artifact=local)
        return local

    def step_screenshot(self, st, idx):
        path = self._capture_screenshot(st["name"], idx,
                                        st.get("argv_template"))
        self.log(f"     saved {path}")

    def _resolve_reference(self, ref):
        candidates = []
        if ref.endswith(".png"):
            candidates.append(os.path.join(self.artifacts, "screenshots", ref))
            candidates.append(os.path.join(self.artifacts, ref))
        else:
            candidates.append(os.path.join(self.artifacts, "screenshots",
                                           ref + ".png"))
            candidates.append(os.path.join(self.artifacts, ref))
        candidates.append(ref)
        for c in candidates:
            if os.path.isfile(c):
                return c
        raise StepFailure(
            f"reference image not found: {ref!r} (looked in "
            f"screenshots/, the artifacts dir, and as the given path)")

    def step_screen_compare(self, st, idx):
        name = st.get("name") or f"cmp_step{idx}"
        current = self._capture_screenshot(name, idx, st.get("argv_template"))
        ref = self._resolve_reference(st["reference"])
        mode = st.get("mode", "match")
        region = st.get("region")
        tol = int(st.get("pixel_tolerance", 24))
        ratio = compare_images(current, ref, region=region,
                               pixel_tolerance=tol,
                               pillow_loader=self.pillow_loader)
        if mode == "match":
            thr = float(st.get("max_diff_ratio", 0.05))
            if ratio is None:
                raise StepFailure(
                    f"screen size differs from reference {ref}; cannot match",
                    artifact=current)
            if ratio > thr:
                raise StepFailure(
                    f"screen differs from reference {ref}: diff ratio "
                    f"{ratio:.4f} > threshold {thr:g}",
                    artifact=current)
            self.log(f"     screen match ok: diff ratio {ratio:.4f} "
                     f"<= {thr:g}")
        else:  # changed
            thr = float(st.get("min_diff_ratio", 0.01))
            if ratio is None or ratio >= thr:
                detail = ("size differs" if ratio is None
                          else f"diff ratio {ratio:.4f}")
                self.log(f"     screen changed ok: {detail} >= {thr:g}")
            else:
                raise StepFailure(
                    f"screen did not change vs reference {ref}: diff ratio "
                    f"{ratio:.4f} < threshold {thr:g}",
                    artifact=current)

    def step_overlay_absent(self, st, idx):
        name = st.get("name") or f"overlay_step{idx}"
        current = self._capture_screenshot(name, idx, st.get("argv_template"))
        ref = self._resolve_reference(st["reference"])
        region = st.get("region")  # None => full screen (full-screen overlay)
        tol = int(st.get("pixel_tolerance", 24))
        ratio = compare_images(current, ref, region=region,
                               pixel_tolerance=tol,
                               pillow_loader=self.pillow_loader)
        thr = float(st.get("max_diff_ratio", 0.02))
        if ratio is not None and ratio <= thr:
            raise StepFailure(
                f"forbidden overlay detected: screen matches template {ref} "
                f"(diff ratio {ratio:.4f} <= {thr:g})",
                artifact=current)
        self.log("     overlay absent ok"
                 + (f" (diff ratio {ratio:.4f} > {thr:g})" if ratio is not None
                    else " (size differs from template)"))

    def step_process_alive(self, st, idx):
        expect = st.get("expect_alive", True)
        args = expand(["developer", "dvt", "process-id-for-bundle-id",
                       "{bundle_id}"], self._placeholder_map())
        r = self.run_cmd(args, what=f"step {idx} process alive check")
        alive = bool(r.ok and r.stdout.strip() and re.search(r"\d+", r.stdout))
        if expect and not alive:
            raise StepFailure(
                f"process is not alive (exit={r.exit_code}, "
                f"stdout={r.stdout.strip()[:120]!r})")
        if not expect and alive:
            m = re.search(r"\d+", r.stdout)
            raise StepFailure(
                f"process is unexpectedly alive (pid {m.group(0) if m else '?'})")
        self.log(f"     process alive check ok (expect_alive={expect})")

    def step_input(self, st, idx):
        ih = self.sc.get("input_hook")
        if ih is None:
            raise StepFailure(
                f"step {idx} is an input step but the scenario has no "
                f"'input_hook'")
        text = st.get("text")
        if text is None:
            actions = ih.get("actions", [])
            if self._hook_action_idx >= len(actions):
                raise StepFailure(
                    f"step {idx}: 'input_hook.actions' exhausted "
                    f"({len(actions)} action(s) defined, "
                    f"{self._hook_action_idx} consumed)")
            text = actions[self._hook_action_idx]
        self._hook_action_idx += 1
        clear_first = st.get("clear_first", ih.get("clear_first", False))
        if not self._hook_pushed_ever and clear_first:
            # clear a possibly stale hook file from an earlier run first
            self._push_hook_file("", idx)
        if clear_first:
            self._hook_buffer = [text]
        else:
            self._hook_buffer.append(text)
        content = "\n".join(self._hook_buffer)
        if content:
            content += "\n"
        self._push_hook_file(content, idx)
        self.log(f"     injected input: {text!r}")

    def _push_hook_file(self, content, idx):
        path = os.path.join(self._staging_dir, "hook_input.txt")
        with open(path, "w") as f:
            f.write(content)
        staged = self.t.resolve_in(path)
        remote = self.sc["input_hook"]["path"]
        args = expand(["apps", "push", "{bundle_id}", "{local}", "{remote}"],
                      {**self._placeholder_map(), "local": staged,
                       "remote": remote})
        r = self.run_cmd(args, what=f"step {idx} input hook push -> {remote}")
        if not r.ok:
            raise StepFailure(
                f"input hook push failed exit={r.exit_code}: {r.tail()}",
                artifact=self._transcript_path)
        self._hook_pushed_ever = True

    def step_crash_check(self, st, idx):
        new, matched = self._crash_delta()
        path = self._write_crash_new(new, matched)
        if matched:
            raise StepFailure(
                f"{len(matched)} new crash report(s) matching rules: "
                f"{matched[:5]}",
                artifact=path)
        self.log(f"     no new matching crash report ({len(new)} new total)")

    def step_log_check(self, st, idx):
        expect = st.get("expect", [])
        forbid = st.get("forbid", [])
        src = st.get("source")
        rp = st.get("remote_path")
        if src:
            entry = next((l for l in self.sc.get("logs", [])
                          if l.get("save_as") == src), None)
            if entry is None:
                raise StepFailure(
                    f"step {idx}: no scenario 'logs' entry with "
                    f"save_as='{src}'")
        elif rp:
            entry = {"remote_path": rp, "save_as": f"step{idx}_log"}
        else:
            raise StepFailure(
                f"step {idx}: log_check needs 'source' or 'remote_path'")
        dest = os.path.join(self.artifacts, "logs", entry["save_as"])
        if entry["save_as"] not in self._fetched_logs:
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            tmpl = entry.get("argv_template",
                             ["apps", "pull", "{bundle_id}", "{remote}",
                              "{local}"])
            cmd_path, needs_fetch = self.t.resolve_out(dest)
            args = expand(tmpl, {**self._placeholder_map(),
                                 "remote": entry["remote_path"],
                                 "local": cmd_path})
            r = self.run_cmd(args, what=f"step {idx} log pull "
                                    f"'{entry['save_as']}'")
            if not r.ok:
                raise StepFailure(
                    f"log pull failed exit={r.exit_code}: {r.tail()}",
                    artifact=dest)
            if needs_fetch:
                self.t.fetch(cmd_path, dest)
            if not os.path.isfile(dest):
                raise StepFailure(f"pulled log file missing: {dest}",
                                  artifact=dest)
            self._fetched_logs.add(entry["save_as"])
        with open(dest, encoding="utf-8", errors="replace") as f:
            text = f.read()
        missing = [t for t in expect if t not in text]
        present = [t for t in forbid if t in text]
        if missing:
            raise StepFailure(
                f"expected text missing from log '{entry['save_as']}': "
                f"{missing}", artifact=dest)
        if present:
            raise StepFailure(
                f"forbidden text present in log '{entry['save_as']}': "
                f"{present}", artifact=dest)
        self.log(f"     log checks ok ({len(expect)} expected, "
                 f"{len(forbid)} forbidden)")

    def _final_crash_gate(self):
        self.log("--- FINAL: crash delta gate (history excluded)")
        new, matched = self._crash_delta()
        path = self._write_crash_new(new, matched)
        if self.sc.get("crash_pull_reports") and new:
            self._pull_crash_reports(new)
        if matched:
            raise StepFailure(
                f"{len(matched)} new crash report(s) matching rules at final "
                f"gate: {matched[:5]}", artifact=path)
        self.log(f"     final crash gate ok: {len(new)} new, "
                 f"{len(matched)} matched")

    # -- cleanup ------------------------------------------------------------------

    def cleanup(self):
        """Always runs, pass or fail. Only declared files are touched: each
        declared injection file is neutralised by pushing empty content (the
        toolchain has no container-file delete command). Nothing else is ever
        touched: no uninstall, no data/save access, no undeclared path."""
        if self._cleaned:
            return
        self._cleaned = True
        self.log("CLEANUP: start")
        cleanup = self.sc.get("cleanup", {})
        files = cleanup.get("files", [])
        for rel in files:
            try:
                path = os.path.join(self._staging_dir or
                                    tempfile.gettempdir(), "cleanup_empty.txt")
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w") as f:
                    f.write("")
                staged = self.t.resolve_in(path)
                args = expand(["apps", "push", "{bundle_id}", "{local}",
                               "{remote}"],
                              {**self._placeholder_map(), "local": staged,
                               "remote": rel})
                cmd_line = self.t.command_line(args)
                self.log(f"CMD: {cmd_line}")
                r = self.t.run(args, timeout=60)
                self.commands_run += 1
                self.log(f"     cleanup push '{rel}' exit={r.exit_code}")
                if not r.ok:
                    self.cleanup_errors.append(
                        f"cleanup push to '{rel}' exit={r.exit_code}")
            except Exception as e:  # cleanup errors must not mask the verdict
                self.cleanup_errors.append(f"cleanup '{rel}': {e}")
                self.log(f"CLEANUP ERROR '{rel}': {e}")
        if cleanup.get("stop_process"):
            pname = self.sc.get("process_name")
            try:
                args = expand(["developer", "dvt", "pkill", "{process_name}"],
                              self._placeholder_map())
                cmd_line = self.t.command_line(args)
                self.log(f"CMD: {cmd_line}")
                r = self.t.run(args, timeout=60)
                self.commands_run += 1
                self.log(f"     cleanup pkill '{pname}' exit={r.exit_code}")
            except Exception as e:
                self.cleanup_errors.append(f"cleanup pkill: {e}")
                self.log(f"CLEANUP ERROR pkill: {e}")
        if self._staging_dir:
            shutil.rmtree(self._staging_dir, ignore_errors=True)
            self._staging_dir = None
        try:
            self.t.dispose()
        except Exception as e:
            self.cleanup_errors.append(f"transport dispose: {e}")
        self.log(f"CLEANUP: done ({len(files)} declared file(s), "
                 f"{len(self.cleanup_errors)} error(s))")

    # -- summary --------------------------------------------------------------------

    def write_summary(self):
        if self._summary_written:
            return
        self._summary_written = True
        verdict = "pass" if self.exit_code == EXIT_PASS else "fail"
        summary = {
            "verdict": verdict,
            "exit_code": self.exit_code,
            "bundle_id": self.sc.get("bundle_id"),
            "transport": self.t.kind,
            "started_at": self.wall_start,
            "duration_s": round(self.monotonic() - self.start, 3),
            "self_check": {
                "status": "fail" if self.self_check_error else "pass",
                "detail": self.self_check_error,
            },
            "internal_error": self.internal_error,
            "steps": self.step_results,
            "failed_step": self.failed_step,
            "crashes": self.crash_summary or {
                "baseline_count": len(self.crash_baseline or []),
                "evaluated": False,
            },
            "cleanup": {
                "declared_files": self.sc.get("cleanup", {}).get("files", []),
                "stop_process": bool(
                    self.sc.get("cleanup", {}).get("stop_process")),
                "errors": self.cleanup_errors,
            },
            "commands_run": self.commands_run,
            "verdict_line": (
                f"VERDICT: {verdict.upper()} (exit {self.exit_code})"
                if verdict == "pass" else
                f"VERDICT: {verdict.upper()} (exit {self.exit_code})"
                + (f" — self-check failed: {self.self_check_error}"
                   if self.self_check_error else "")
                + (f" — internal error: {self.internal_error}"
                   if self.internal_error else "")
                + (f" — failed at step {self.failed_step['index']} "
                   f"({self.failed_step['type']}): {self.failed_step['reason']}"
                   if self.failed_step else "")),
        }
        os.makedirs(self.artifacts, exist_ok=True)
        path = os.path.join(self.artifacts, "summary.json")
        with open(path, "w") as f:
            f.write(redact(json.dumps(summary, indent=2, ensure_ascii=False)))
            f.write("\n")
        verdict_line = summary["verdict_line"]
        self.log(verdict_line)
        return verdict_line

    # -- top-level run ---------------------------------------------------------------

    def _setup(self):
        try:
            os.makedirs(self.artifacts, exist_ok=True)
        except OSError as e:
            print(f"error: cannot create artifacts dir {self.artifacts}: {e}",
                  file=sys.stderr)
            raise SelfCheckError(f"artifacts dir not usable: {e}")
        probe = os.path.join(self.artifacts, ".write-probe")
        try:
            with open(probe, "w") as f:
                f.write("x")
            os.remove(probe)
        except OSError as e:
            raise SelfCheckError(
                f"artifacts dir not writable: {self.artifacts}: {e}")
        self._transcript_fp = open(self._transcript_path, "w")
        self._staging_dir = tempfile.mkdtemp(prefix="staging-",
                                             dir=self.artifacts)
        self.log("=== device_verify run started ===")
        self.log(f"transport: {self.t.describe()}")
        self.log(f"bundle_id: {self.sc['bundle_id']}")
        self.log(f"artifacts: {self.artifacts}")
        self.log(f"timeouts: initial_s={self.initial_s:g} "
                 f"total_s={self.total_s:g} per_command_s={self.per_command_s:g} "
                 f"poll_s={self.poll_s:g}")

    def _run_inner(self):
        self._setup()
        try:
            try:
                self.self_check()
                self.log("SELF-CHECK: pass")
            except SelfCheckError as e:
                self.self_check_error = str(e)
                self.exit_code = EXIT_SELFCHECK
                self.log(f"SELF-CHECK: FAIL: {e}")
            except (TransportMissing, TransportTimeout, StepFailure) as e:
                self.self_check_error = str(e)
                self.exit_code = EXIT_SELFCHECK
                self.log(f"SELF-CHECK: FAIL: {e}")
            if self.exit_code == EXIT_PASS:
                self._run_steps()
                if self.failed_step is None:
                    try:
                        self._final_crash_gate()
                    except (StepFailure, TransportMissing,
                            TransportTimeout) as e:
                        reason = getattr(e, "reason", None) or str(e)
                        self.failed_step = {"index": None,
                                            "type": "final_crash_gate",
                                            "reason": reason,
                                            "artifact": None}
                        self.exit_code = EXIT_FAIL
                        self.log(f"FINAL CRASH GATE FAIL: {reason}")
        finally:
            # cleanup() and write_summary() log to the transcript, so the
            # transcript file must stay open until both have finished.
            try:
                self.cleanup()
                self.write_summary()
            finally:
                if self._transcript_fp is not None:
                    try:
                        self._transcript_fp.close()
                    except Exception:
                        pass
                    self._transcript_fp = None
        return self.exit_code

    def run(self):
        try:
            return self._run_inner()
        except Exception as e:  # unexpected: internal error, never a pass
            self.internal_error = f"{type(e).__name__}: {e}"
            self.exit_code = EXIT_INTERNAL
            try:
                self.log(f"INTERNAL ERROR: {self.internal_error}")
                self.log(traceback.format_exc()[-800:])
            except Exception:
                pass
            try:
                self.cleanup()
            except Exception:
                pass
            try:
                self.write_summary()
            except Exception:
                pass
            return self.exit_code


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------


def build_parser():
    p = argparse.ArgumentParser(
        prog="device_verify.py",
        description="Scenario-driven on-device regression smoke verification "
                    "for an already-installed app (launch, scripted input via "
                    "the container input hook, screenshots, crash delta, log "
                    "checks, whitelisted cleanup).",
        epilog="Example:\n"
               "  python3 tools-linux/device_verify.py run "
               "--scenario scenario.json --artifacts ./artifacts\n\n"
               "Exit codes: 0 pass, 1 verification failure, 2 usage error, "
               "3 self-check failure, 4 internal error.\n"
               "Scenario schema: see docs/LINUX.md and "
               "tools-linux/examples/device_walkthrough.example.json",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    sub = p.add_subparsers(dest="command", required=True, metavar="command")
    run_p = sub.add_parser(
        "run",
        help="run one verification scenario end to end",
        description="Run one scenario: self-checks, launch, steps, crash "
                    "delta gate, cleanup, artifacts.",
    )
    run_p.add_argument("--scenario", required=True, metavar="JSON",
                       help="path to the scenario JSON file")
    run_p.add_argument("--artifacts", required=True, metavar="DIR",
                       help="output directory for transcript.log, "
                            "summary.json, screenshots/, logs/ and the crash "
                            "delta (created if missing)")
    return p


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.command != "run":  # pragma: no cover (argparse enforces)
        parser.error(f"unknown command {args.command!r}")
        return EXIT_USAGE

    try:
        with open(args.scenario, encoding="utf-8") as f:
            sc = json.load(f)
    except OSError as e:
        print(f"error: cannot read scenario file {args.scenario}: {e}",
              file=sys.stderr)
        return EXIT_USAGE
    except json.JSONDecodeError as e:
        print(f"error: scenario file {args.scenario} is not valid JSON: {e}",
              file=sys.stderr)
        return EXIT_USAGE

    try:
        validate_scenario(sc)
    except ScenarioError as e:
        print(f"error: invalid scenario: {e}", file=sys.stderr)
        return EXIT_SELFCHECK

    try:
        transport = build_transport(sc)
    except ScenarioError as e:
        print(f"error: {e}", file=sys.stderr)
        return EXIT_SELFCHECK

    v = Verifier(sc, args.artifacts, transport)
    return v.run()


if __name__ == "__main__":
    sys.exit(main())
