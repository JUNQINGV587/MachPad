"""Objective-C class -> superclass table built from macOS SDK framework headers.

Replaces the macOS-only `macinfo` helper: the Linux port cannot dlopen macOS
libraries, so class hierarchies come from the SDK's @interface declarations.
Classes not found there fall back to NSObject in convert_app.classify().
"""
import os
import re

from toolchain import MACOS_SDK

INTERFACE = re.compile(r"@interface\s+([A-Za-z_]\w*)\s*:\s*([A-Za-z_]\w*)")


class MacClassTable:
    def __init__(self, sdk=None):
        self.sdk = sdk or MACOS_SDK
        self.sup = {}
        root = os.path.join(self.sdk, "System", "Library", "Frameworks")
        if os.path.isdir(root):
            for fw in sorted(os.listdir(root)):
                if not fw.endswith(".framework"):
                    continue
                for sub in ("Headers", os.path.join("Versions", "A", "Headers")):
                    headers = os.path.join(root, fw, sub)
                    if os.path.isdir(headers):
                        self._scan(headers)
        usr_inc = os.path.join(self.sdk, "usr", "include")
        if os.path.isdir(usr_inc):
            self._scan(usr_inc)

    def _scan(self, directory):
        for d, _, files in os.walk(directory):
            for f in files:
                if not f.endswith(".h"):
                    continue
                try:
                    with open(os.path.join(d, f), errors="ignore") as fp:
                        text = fp.read()
                except OSError:
                    continue
                for m in INTERFACE.finditer(text):
                    self.sup.setdefault(m.group(1), m.group(2))

    def superclass(self, cls):
        return self.sup.get(cls)
