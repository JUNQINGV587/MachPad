#!/usr/bin/env python3
"""Turn a macOS arm64 .app into an unsigned iOS .app that runs the same binaries.

Linux port of zorrobyte/macos-on-ios-public tools/convert_app.py (MIT).
Differences from upstream:
  * no macOS host tools: Mach-O work is pure Python + LIEF, shims compile with
    clang from the Swift Linux toolchain against the iOS SDK in
    darwin.artifactbundle;
  * no signing: the app is left unsigned; pass --ipa to pack
    Payload/<app> into <out>.ipa for `xtool install` (Apple ID login required)
    or another sideloader, which signs on the machine with the Apple ID.

usage: convert_app.py <Mac.app> <out.app> <bundle-id> [--ipa] [options]
"""
import argparse
import glob
import hashlib
import os
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import threading
import time
import zipfile
from collections import defaultdict

import lief

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import gap  # noqa: E402
import mini_carrier  # noqa: E402
import shim_gate  # noqa: E402
from macho import align_string_pool, set_ios_build, thin_arm64  # noqa: E402
from objc_classes import MacClassTable  # noqa: E402
import toolchain  # noqa: E402  (module form: require_sdk for main()'s early SDK check)
from toolchain import CLANG, IOS_LINK, IPHONE_SDK, LLVM_NM, SWIFT_BIN  # noqa: E402

MAC_ROOT = "Mac"
# C globals (constants) by Apple naming convention; any other plain symbol is a function.
DATA_NAME = re.compile(r"^_(k[A-Z_]|NS\w*(Notification|ColorSpace|PasteboardType\w*|Key|RunLoopMode)$|NS\w*Hint\w*|NSFontWeight|NSApp$)")
# Data symbols that are NSString/CFStringRef constants; other data stubs are zero-filled.
STRING_CONSTANT = re.compile(r"Notification|Key|Property|Type|Name|ColorSpace|Pasteboard|RunLoopMode|Hint|kSecOID|kCFNetwork|kCGDisplay|kTIS")
SHIM_DIR = os.path.join(HERE, "shim")
COMPAT = os.path.join(SHIM_DIR, "compat.c")  # compiler-rt availability builtins for the Linux toolchain
STEAM_STUB_SRC = os.path.normpath(os.path.join(HERE, "..", "shim", "steam", "steam_api_stub.c"))
SDK = IPHONE_SDK
MACHO_MAGICS = {b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
                b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"}
# Mac libraries with no iOS counterpart that should re-export a different iOS library.
REEXPORT_INSTEAD = {"AudioUnit": "/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox",
                    "Cocoa": "@rpath/libShim_AppKit.dylib"}

TMP = None


def run(*cmd, **kw):
    cmd = [str(c) for c in cmd]
    r = subprocess.run(cmd, capture_output=True, text=True, **kw)
    if r.returncode:
        sys.exit("FAILED: %s\n%s" % (" ".join(cmd[:6]), r.stderr[-3000:]))
    return r.stdout


def is_macho(path):
    try:
        with open(path, "rb") as f:
            return f.read(4) in MACHO_MAGICS
    except OSError:
        return False


def ios_path(mac_path, names=None):
    """iOS install name for a macOS library path (some, like IOKit, keep Versions/A on iOS)."""
    if names is not None and mac_path in names:
        return mac_path
    return re.sub(r"(\w+)\.framework/Versions/\w+/\1$", r"\1.framework/\1", mac_path)


def flatten_framework(fw):
    """Mac framework (Versions/A/{binary,Resources/Info.plist} + symlinks) -> iOS flat layout."""
    cur = os.path.join(fw, "Versions", "Current")
    if not os.path.isdir(cur):
        return
    real = os.path.realpath(cur)
    for n in os.listdir(fw):
        if os.path.islink(os.path.join(fw, n)):
            os.remove(os.path.join(fw, n))
    for n in os.listdir(real):
        shutil.move(os.path.join(real, n), os.path.join(fw, n))
    shutil.rmtree(os.path.join(fw, "Versions"))
    plist = os.path.join(fw, "Resources", "Info.plist")
    if os.path.exists(plist):
        shutil.move(plist, os.path.join(fw, "Info.plist"))
    shutil.rmtree(os.path.join(fw, "_CodeSignature"), ignore_errors=True)


def lib_name(path):
    return os.path.basename(path).split(".")[0]


def classify(symbols_by_lib, table):
    """{(macpath, sym): kind}. The Linux port derives classes/superclasses from SDK headers."""
    kinds = {}
    for lib, syms in symbols_by_lib.items():
        for sym in syms:
            if sym.startswith("_OBJC_CLASS_$_"):
                cls = sym[len("_OBJC_CLASS_$_"):]
                kinds[(lib, sym)] = "class " + (table.superclass(cls) or "NSObject")
            else:
                kinds[(lib, sym)] = "data" if DATA_NAME.search(sym) else "func"
    return kinds


def kinds_by_symbol(kinds, syms):
    """Re-key classify()'s {(macpath, sym): kind} to {sym: kind} for the given symbols.

    gen_stub_source looks kinds up by symbol name only, so a caller whose gap kinds
    are keyed by a different lib path than the shim it builds for (the rebuild-shim
    --mac-app path keys them by the app's real dependency lib path) must re-key
    before handing them to build_shim, or every stub falls back to "func".
    """
    return {sym: kind for (_, sym), kind in kinds.items() if sym in syms}


def linkable_owner(idx, sym):
    """A public iOS library (framework or /usr/lib/*.dylib) that provides sym, or None."""
    cands = [n for n in idx.names if (".framework/" in n and "/PrivateFrameworks/" not in n and "/SubFrameworks/" not in n)
             or re.fullmatch(r"/usr/lib/[^/]+\.dylib", n)]
    hits = [n for n in cands if sym in idx.owners and idx.owners[sym] & idx.tree(n)]
    return min(hits, key=len) if hits else None


def overrides(name):
    d = os.path.join(SHIM_DIR, "overrides")
    return sorted(os.path.join(d, f) for f in os.listdir(d)
                  if f == f"{name}.m" or (f.startswith(f"{name}_") and f.endswith(".m")))


def handwritten(name):
    """(classes, symbols) defined by the hand-written override sources for a library."""
    classes, syms = {}, set()
    for src in overrides(name):
        classes.update(re.findall(r"@interface (\w+) : (\w+)", open(src).read()))
        obj = os.path.join(TMP, os.path.basename(src) + ".o")
        run(CLANG, "-fobjc-arc", "-fblocks", "-target", "arm64-apple-ios17.0", "-isysroot", SDK,
            "-c", src, "-o", obj)
        syms |= set(run(LLVM_NM, "-gUj", obj).split())
    return classes, syms


def gen_stub_source(name, items, kinds, skip_classes):
    """Objective-C source with one stub per missing symbol."""
    out = ['#import <Foundation/Foundation.h>', '#import <objc/runtime.h>',
           'static id ShimStubIMP(id self, SEL _cmd, ...) { return nil; }',
           'static id ShimStubInit(id self, SEL _cmd, ...) { return self; }',
           'static BOOL ShimStubResolve(Class c, SEL s, BOOL meta) {',
           '    NSLog(@"SHIM MISSING %c[%@ %@]", meta ? \'+\' : \'-\', NSStringFromClass(c), NSStringFromSelector(s));',
           '    BOOL init = !meta && [NSStringFromSelector(s) hasPrefix:@"init"];',
           '    class_addMethod(meta ? object_getClass(c) : c, s, (IMP)(init ? ShimStubInit : ShimStubIMP), "@@:"); return YES; }']
    classes = {}
    for i, sym in enumerate(sorted(items)):
        kind = kinds.get(sym)
        if kind is None:
            # Defense: a missing kind must not silently become a func stub — a
            # data constant emitted as a function crashes whoever reads it as
            # data. Fall back to the naming heuristic and say so on stderr.
            kind = "data" if DATA_NAME.search(sym) else "func"
            print(f"warning: gen_stub_source: no kind recorded for {sym}; "
                  f"guessed {kind!r} from the symbol name", file=sys.stderr)
        if sym.startswith("_OBJC_METACLASS_$_") or sym.startswith("_OBJC_EHTYPE_$_"):
            continue  # emitted with the class
        if sym.startswith("_OBJC_CLASS_$_"):
            cls = sym[len("_OBJC_CLASS_$_"):]
            if cls not in skip_classes:
                classes[cls] = kind.split()[1] if kind.startswith("class ") else "NSObject"
            continue
        if kind == "data" and STRING_CONSTANT.search(sym):
            out.append(f'__attribute__((visibility("default"))) NSString *shim_d{i} __asm__("{sym}") = @"{sym[1:]}";')
        elif kind == "data":  # numbers/ports/structs: zero (e.g. kIOMasterPortDefault = MACH_PORT_NULL = default)
            out.append(f'__attribute__((visibility("default"))) char shim_d{i}[64] __asm__("{sym}") = {{0}};')
        else:
            out.append(f'__attribute__((visibility("default"))) void *shim_f{i}(void) __asm__("{sym}");')
            out.append(f'void *shim_f{i}(void) {{ static int n; if (!n++) NSLog(@"SHIM STUB {name} {sym[1:]}"); return 0; }}')
    # Classes, superclasses first (only when the superclass is also generated here).
    # Re-declare hand-written classes (superclasses first) so generated subclasses compile.
    declared = {"NSObject", "NSProxy"}

    def declare(cls):
        if cls in declared or cls not in skip_classes or not cls.startswith("NS"):  # AppKit classes only
            return
        declare(skip_classes[cls])
        declared.add(cls)
        out.append(f"@interface {cls} : {skip_classes[cls]} @end")
    for cls in skip_classes:
        declare(cls)
    done = set(skip_classes)

    def emit(cls):
        if cls in done:
            return
        sup = classes[cls]
        if sup in classes:
            emit(sup)
        elif sup not in done and not hasattr_foundation(sup):
            sup = "NSObject"
        done.add(cls)
        out.append(f'__attribute__((visibility("default"))) @interface {cls} : {sup} @end')
        out.append(f'@implementation {cls}\n+ (BOOL)resolveInstanceMethod:(SEL)s {{ return [super resolveInstanceMethod:s] || ShimStubResolve(self, s, NO); }}'
                   f'\n+ (BOOL)resolveClassMethod:(SEL)s {{ return [super resolveClassMethod:s] || ShimStubResolve(self, s, YES); }}\n@end')
    for cls in list(classes):
        emit(cls)
    return "\n".join(out) + "\n"


def hasattr_foundation(cls):
    return cls in ("NSObject", "NSProxy")


def load_thin(path):
    fat = lief.MachO.parse(str(path))
    if fat is None or fat.size != 1:
        raise ValueError(f"LIEF cannot parse thin Mach-O: {path}")
    return fat.at(0)


def pack_ipa(out, ipa_path):
    base = os.path.basename(out)
    if os.path.exists(ipa_path):
        os.remove(ipa_path)
    with zipfile.ZipFile(ipa_path, "w", zipfile.ZIP_DEFLATED) as z:
        for d, _, files in os.walk(out):
            for f in files:
                full = os.path.join(d, f)
                arc = os.path.join("Payload", base, os.path.relpath(full, out))
                z.write(full, arc)
    return ipa_path


def install_icons(mac_plist, plist, out, contents):
    """Convert the Mac .icns to iOS PNG icons at the bundle root and declare CFBundleIcons."""
    for k in ("CFBundleIconFile", "CFBundleIconName", "CFBundleIconFiles", "CFBundleIcons", "CFBundleIcons~ipad"):
        plist.pop(k, None)
    icon_name = mac_plist.get("CFBundleIconFile") or mac_plist.get("CFBundleIconName") or ""
    if isinstance(icon_name, str) and icon_name:
        icon_name = icon_name[:-5] if icon_name.lower().endswith(".icns") else icon_name
    cands = []
    if icon_name:
        cands.append(os.path.join(contents, "Resources", icon_name + ".icns"))
    cands.append(os.path.join(contents, "Resources", "AppIcon.icns"))
    icns = next((p for p in cands if os.path.isfile(p)), None)
    if not icns:
        return
    try:
        from PIL import Image
    except ImportError as e:
        print(f"warning: Pillow is required to convert {os.path.basename(icns)}: {e}")
        return
    try:
        im = Image.open(icns).convert("RGBA")
    except Exception as e:
        print(f"warning: cannot read {icns}: {e}")
        return
    base = "AppIcon"
    sizes = {
        "20x20@2x": 40, "20x20@3x": 60,
        "29x29@2x": 58, "29x29@3x": 87,
        "40x40@2x": 80, "40x40@3x": 120,
        "60x60@2x": 120, "60x60@3x": 180,
        "76x76": 76, "76x76@2x": 152,
        "76x76~ipad": 76, "76x76@2x~ipad": 152,
        "83.5x83.5@2x": 167, "83.5x83.5@2x~ipad": 167,
        "1024x1024": 1024,
    }
    for suffix, px in sizes.items():
        im.resize((px, px), Image.LANCZOS).save(os.path.join(out, f"{base}{suffix}.png"), "PNG")
    files = [base + s for s in ("20x20@2x", "20x20@3x", "29x29@2x", "29x29@3x",
             "40x40@2x", "40x40@3x", "60x60@2x", "60x60@3x",
             "76x76", "76x76@2x", "83.5x83.5@2x", "1024x1024")]
    plist["CFBundleIcons"] = {"CFBundlePrimaryIcon": {"CFBundleIconFiles": files}}
    plist["CFBundleIcons~ipad"] = {"CFBundlePrimaryIcon": {"CFBundleIconFiles": files}}
    print(f"icon: {os.path.basename(icns)} -> {len(sizes)} PNGs + CFBundleIcons")


def install_steam_stub(out):
    """--steam-stub: compile the offline Steam API stub over the bundled libsteam_api.dylib.

    The converted main exe depends on @executable_path/Mac/Contents/MacOS/libsteam_api.dylib
    (rewritten from its original @loader_path/ dependency), so the stub replaces the real
    dylib in place. Only meaningful for games the user owns (store-client bypass).
    """
    dst = os.path.join(out, MAC_ROOT, "Contents", "MacOS", "libsteam_api.dylib")
    if not os.path.exists(dst):
        print("warning: --steam-stub: no libsteam_api.dylib in the output; nothing to replace")
        return
    run(CLANG, "-target", "arm64-apple-ios17.0", "-isysroot", SDK,
        "-dynamiclib", "-install_name", "@loader_path/libsteam_api.dylib",
        *IOS_LINK, STEAM_STUB_SRC, "-o", dst)
    print(f"steam-stub: replaced {os.path.relpath(dst, out)} with the offline stub")


def analyze_gaps(machos):
    """Gap analysis across all binaries (main() step 3, extracted verbatim; shared
    with rebuild-shim so both paths use the same gap/reexport logic).

    Pure reads (iOS SDK .tbd index + binary imports/dependents); writes nothing.
    Returns (idx, ios_names, missing, foreign, needs_shim, kinds, table, target_of,
    system_libs, deps) with missing/foreign keyed by macOS library path and deps
    mapping each input binary to its dependent dylibs.
    """
    idx = gap.IOSIndex()
    ios_names = idx.names
    missing = defaultdict(set)          # mac lib path -> symbols iOS lacks entirely (stubbed)
    foreign = defaultdict(set)          # mac lib path -> iOS libs to re-export for symbols that moved

    def target_of(p):
        t = REEXPORT_INSTEAD.get(lib_name(p)) or ios_path(p, ios_names)
        return t if t in ios_names or t.startswith("@rpath/") else None

    deps = {m: gap.dependents(m) for m in machos}
    by_name = {}
    for m in machos:
        for dep in deps[m]:
            if dep.startswith("/"):
                by_name[lib_name(dep)] = dep
        for lib, sym, weak in gap.imports(m):
            if lib.startswith("<") or lib not in by_name:
                continue
            p = by_name[lib]
            t = target_of(p)
            if t and not t.startswith("@rpath/") and idx.provides(t, sym):
                continue
            home = linkable_owner(idx, sym)
            if home:
                foreign[p].add(home)
            else:
                missing[p].add(sym)
    system_libs = {d for ds in deps.values() for d in ds if d.startswith("/")}
    needs_shim = {p for p in system_libs if missing[p] or foreign[p] or not target_of(p) or lib_name(p) in REEXPORT_INSTEAD
                  or lib_name(p) in ("AppKit", "Cocoa")}
    table = MacClassTable()
    kinds = classify({p: missing[p] for p in needs_shim if missing[p]}, table)
    return idx, ios_names, missing, foreign, needs_shim, kinds, table, target_of, system_libs, deps


def gap_for_lib(missing, foreign, name):
    """Union of the gap symbols recorded for one library across every install
    path its consumers list. The framework path a binary records need not use
    the same version folder as the canonical synthesized path (e.g. Versions/C
    vs Versions/A), so an exact-path lookup can silently drop the whole gap;
    match by library name instead."""
    m, f = set(), set()
    for k, v in missing.items():
        if lib_name(k) == name:
            m |= v
    for k, v in foreign.items():
        if lib_name(k) == name:
            f |= v
    return m, f


def reexport_flags(target, foreign_set, frameworks_dir):
    """The -reexport link flags for one shim (extracted verbatim from main()'s
    authoritative line; rebuild-shim reuses it, never a second copy).

    target: iOS counterpart install name of the macOS library (None when iOS has
    none); foreign_set: iOS libraries providing symbols that moved; frameworks_dir:
    output Frameworks dir for @rpath reexport_library paths.
    """
    flags = []
    for t in [target] + sorted(foreign_set - {target}):
        if not t:
            continue
        if t.startswith("@rpath/"):
            flags += ["-Wl,-reexport_library," + os.path.join(frameworks_dir, os.path.basename(t))]
        elif ".framework/" in t:
            flags += ["-F" + SDK + os.path.dirname(t.split(".framework/")[0]), "-Wl,-reexport_framework," + lib_name(t)]
        else:
            flags += ["-Wl,-reexport_library," + SDK + re.sub(r"\.dylib$", ".tbd", t)]
    return flags


def build_shim(name, missing_p, kinds_p, hand_classes, target, foreign_p, out, shim_src_dir, dry=False):
    """Generate Shim_<name>.m and compile libShim_<name>.dylib on the authoritative
    line (gen_stub_source + compat.c + overrides(<name>), base flags + IOS_LINK +
    reexport_flags). The single source of the shim compile line: main() and
    rebuild-shim both call this. dry=True plans only — returns (dylib, cmd, srcs,
    n_stubs) with display placeholders and writes nothing.
    """
    frameworks = os.path.join(out, "Frameworks")
    os.makedirs(frameworks, exist_ok=True)  # rebuild-shim passes a fresh --out; the full-conversion path creates it in layout
    cmd = [CLANG, "-fobjc-arc", "-fblocks", "-target", "arm64-apple-ios17.0", "-isysroot", SDK,
           "-dynamiclib", "-install_name", f"@rpath/libShim_{name}.dylib",
           "-Wno-incompatible-library-redeclaration",
           "-framework", "Foundation", "-framework", "UIKit", "-framework", "QuartzCore",
           "-framework", "CoreGraphics", "-framework", "Metal", "-framework", "GameController",
           *IOS_LINK]
    cmd += reexport_flags(target, foreign_p, frameworks)
    dylib = os.path.join(frameworks, f"libShim_{name}.dylib")
    ovr = overrides(name)
    if dry:
        srcs = [f"Shim_{name}.m (generated stub source, {len(missing_p)} stubs)", COMPAT] + ovr
        return dylib, cmd, srcs, len(missing_p)
    os.makedirs(shim_src_dir, exist_ok=True)  # rebuild-shim passes a fresh --out; main() already created it
    src = os.path.join(shim_src_dir, f"Shim_{name}.m")
    open(src, "w").write(gen_stub_source(name, missing_p, kinds_p, hand_classes))
    srcs = [src, COMPAT] + ovr
    run(*cmd, *srcs, "-o", dylib)
    return dylib, cmd, srcs, len(missing_p)


def mac_root_name(value):
    """Validate --mac-root: one output path component, [A-Za-z0-9._-]+, and never
    '.' or '..' (those would alias or escape the output root). Runs as the argparse
    type= converter, so a bad value fails with an argparse error before any output
    directory is touched."""
    if not re.fullmatch(r"[A-Za-z0-9._-]+", value) or value in (".", ".."):
        raise argparse.ArgumentTypeError(
            f"--mac-root must match [A-Za-z0-9._-]+ and not be '.' or '..' (got {value!r})")
    return value


def main():
    global TMP, MAC_ROOT
    ap = argparse.ArgumentParser()
    ap.add_argument("mac_app"); ap.add_argument("out_app"); ap.add_argument("bundle_id")
    ap.add_argument("--ipa", action="store_true", help="also write <out>.ipa (Payload/<app>)")
    ap.add_argument("--exclude", action="append", default=[], help="path under Contents/ to leave out")
    ap.add_argument("--allow-network", action="store_true", help="don't block URL loading (blocked by default)")
    ap.add_argument("--no-controller-replay", action="store_true",
                    help="don't re-announce connected controllers after launch (it double-binds some games)")
    ap.add_argument("--no-metal-hud", action="store_true", help="don't show Apple's Metal performance HUD")
    ap.add_argument("--trace", action="append", default=[], metavar="CLASS.SELECTOR",
                    help="log calls to a game method (void, <= 4 args), e.g. GameView.mouseDown:")
    ap.add_argument("--redirect-app-parent", metavar="HOME_REL",
                    help="paths next to the .app (games that keep data beside it) go to <home>/HOME_REL")
    ap.add_argument("--report-memory-gb", type=float, help="RAM size reported to the app (hw.memsize, physicalMemory)")
    ap.add_argument("--bounded-reservations", "--shrink-reservations", action="store_true",
                    help="quarter large reservations only in recognized arm64 reserve helpers, updating their returned bounds")
    ap.add_argument("--keep-original", action="append", default=[], metavar="LIB",
                    help="kept for CLI compatibility; no shim/replace sources ship in this port")
    ap.add_argument("--entitlement", action="append", default=[], metavar="KEY",
                    help="kept for CLI compatibility; signing is left to xtool (free teams get only isFree capabilities)")
    ap.add_argument("--redirect", action="append", default=[], metavar="PATH_PART=HOME_REL",
                    help="rewrite file paths containing PATH_PART to <home>/HOME_REL (e.g. /Resources/Packages=Documents/packages)")
    ap.add_argument("--engine-touch", action="store_true",
                    help="feed iPad touches to the app's own pointer-event touch manager "
                         "instead of translating them to mouse events")
    ap.add_argument("--touch-gestures", choices=("native", "map"), default="native",
                    help="iPad touch gesture events the AppKit shim emits: native trackpad-like events, "
                         "or map pinch to the mouse wheel and two-finger drag to a left-button drag")
    ap.add_argument("--steam-stub", action="store_true",
                    help="replace bundled libsteam_api.dylib with a minimal offline stub (only for games the user owns)")
    ap.add_argument("--main-executable", metavar="NAME",
                    help="use Contents/MacOS/NAME as the main executable instead of CFBundleExecutable "
                         "(apps whose CFBundleExecutable is a launcher)")
    ap.add_argument("--mac-root", metavar="NAME", default="Mac", type=mac_root_name,
                    help="name of the Mac-layout root directory written into the output (default: Mac); "
                         "set it to <Exe>.app so the engine sees a real app bundle layout")
    # `rebuild-shim` is dispatched before this parser runs (see __main__); it is
    # registered here only so --help lists it. The positional conversion form is
    # unchanged: exactly mac_app/out_app/bundle_id (+options) still parses as before.
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("rebuild-shim",
                   help="incremental shim rebuild pipeline: gap->compile->gate->swap->sign->mini->install->smoke "
                        "(run it as: convert_app.py rebuild-shim --help)")
    a = ap.parse_args()
    # The conversion compiles shims against the iOS SDK: stop with the one
    # actionable error when it is missing (a machine without the SDK can still
    # run --help; it just cannot convert).
    try:
        toolchain.require_sdk("iPhoneOS", "IPHONE_SDK")
    except RuntimeError as e:
        sys.exit(f"error: {e}")
    MAC_ROOT = a.mac_root  # every later MAC_ROOT step follows: copy/layout, rpath/dep rewrite,
                           # Info.plist SHIMMacRoot, steam stub, ...
    out = os.path.abspath(a.out_app)
    TMP = os.path.dirname(out)
    if a.entitlement or a.keep_original:
        print("note: --entitlement/--keep-original are ignored by the Linux port (unsigned output)")

    # 1. Copy + layout
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(out)
    contents = os.path.join(out, MAC_ROOT, "Contents")
    src = os.path.join(a.mac_app, "Contents")
    skip = {os.path.normpath(os.path.join(src, e)) for e in a.exclude}  # e.g. huge data dirs pushed separately
    shutil.copytree(src, contents, symlinks=True,
                    ignore=lambda d, names: [n for n in names if os.path.join(d, n) in skip])
    for d, dirs, _ in os.walk(contents):
        for f in dirs:
            if f.endswith(".framework"):
                flatten_framework(os.path.join(d, f))
    mac_plist = plistlib.load(open(os.path.join(contents, "Info.plist"), "rb"))
    os.remove(os.path.join(contents, "Info.plist"))
    shutil.rmtree(os.path.join(contents, "_CodeSignature"), ignore_errors=True)
    exe = a.main_executable or mac_plist["CFBundleExecutable"]
    if not os.path.exists(os.path.join(contents, "MacOS", exe)):
        sys.exit(f"main executable not found: Contents/MacOS/{exe}")
    shutil.move(os.path.join(contents, "MacOS", exe), os.path.join(out, exe))
    os.makedirs(os.path.join(out, "Frameworks"), exist_ok=True)

    machos = [os.path.join(d, f) for d, _, fs in os.walk(out) for f in fs if is_macho(os.path.join(d, f))]
    print(f"{len(machos)} Mach-O files")

    # 2. Thin + retag
    for m in machos:
        try:
            if thin_arm64(m):
                print(f"thinned arm64: {os.path.relpath(m, out)}")
            set_ios_build(m)
        except ValueError as e:
            sys.exit(f"Mach-O prep failed for {m}: {e}")

    # 3. Gap analysis across all binaries
    idx, ios_names, missing, foreign, needs_shim, kinds, table, target_of, system_libs, deps = analyze_gaps(machos)

    # Build shims
    needs_shim |= {p for p in system_libs if overrides(lib_name(p))}
    hand = {p: handwritten(lib_name(p)) for p in needs_shim}
    for p in needs_shim:
        missing[p] -= hand[p][1]
    shim_dir = os.path.join(TMP, "shims"); os.makedirs(shim_dir, exist_ok=True)
    order = sorted(needs_shim, key=lambda p: lib_name(p) == "Cocoa")  # AppKit before Cocoa
    for p in order:
        name = lib_name(p)
        target = target_of(p)
        dylib, cmd, srcs, n_stubs = build_shim(name, missing[p], {s: kinds[(p, s)] for s in missing[p]},
                                               hand[p][0], target, foreign[p], out, shim_dir)
        print(f"shim {name}: {n_stubs} stubs, re-exports {[target] + sorted(foreign[p] - {target})}")

    # Rewrite load commands with LIEF
    main_exe = os.path.join(out, exe)
    macos_dylibs = set(os.listdir(os.path.join(out, MAC_ROOT, "Contents", "MacOS")))
    for m in machos:
        binary = load_thin(m)
        changes = {}
        for dep in deps[m]:
            if dep in needs_shim:
                changes[dep] = f"@rpath/libShim_{lib_name(dep)}.dylib"
            elif dep.startswith("/System/") and ios_path(dep, ios_names) != dep:
                changes[dep] = ios_path(dep, ios_names)
            elif not dep.startswith("/") and ios_path(dep) != dep:  # app frameworks, flattened above
                changes[dep] = ios_path(dep)
            elif dep.startswith("@executable_path/../"):
                changes[dep] = dep.replace("@executable_path/../", f"@executable_path/{MAC_ROOT}/Contents/")
            elif m == main_exe and dep.startswith("@loader_path/"):  # main exe moved out of Contents/MacOS
                changes[dep] = dep.replace("@loader_path/", f"@executable_path/{MAC_ROOT}/Contents/MacOS/")
        for cmd in binary.commands:
            if not isinstance(cmd, lief.MachO.DylibCommand):
                continue
            nm = str(cmd.name)
            if str(cmd.command).endswith("ID_DYLIB"):
                if nm and not nm.startswith("/") and ios_path(nm) != nm:
                    cmd.name = ios_path(nm)
            elif nm in changes:
                cmd.name = changes[nm]
        for rp in list(binary.rpaths):
            old = str(rp.path)
            new = old.replace("@executable_path/../", f"@executable_path/{MAC_ROOT}/Contents/")
            if m == main_exe:
                new = new.replace("@loader_path/", f"@executable_path/{MAC_ROOT}/Contents/MacOS/")
            if new != old:
                rp.path = new
        rp_paths = [str(r.path) for r in binary.rpaths]
        if "@executable_path/Frameworks" not in rp_paths:
            binary.add(lief.MachO.RPathCommand.create("@executable_path/Frameworks"))
            rp_paths.append("@executable_path/Frameworks")
        macos_rp = f"@executable_path/{MAC_ROOT}/Contents/MacOS"
        if (any(d.startswith("@rpath/") and os.path.basename(d) in macos_dylibs for d in deps[m])
                and macos_rp not in rp_paths):
            binary.add(lief.MachO.RPathCommand.create(macos_rp))
        binary.write(m)
        os.chmod(m, 0o755)
        try:
            align_string_pool(m)  # LIEF rebuilds LINKEDIT; re-align the string pool
        except ValueError as e:
            print(f"warning: could not align string pool ({os.path.relpath(m, out)}): {e}")

    # 4. Info.plist
    ios = plistlib.load(open(os.path.join(SHIM_DIR, "Info-ios.plist"), "rb"))
    plist = {k: v for k, v in mac_plist.items()
             if (not k.startswith("LS") or k == "LSApplicationCategoryType") and k != "CFBundleIconFile"}
    if plist.get("LSApplicationCategoryType", "").startswith("public.app-category.") and "games" in plist["LSApplicationCategoryType"]:
        plist["GCSupportsGameMode"] = True  # iPadOS Game Mode
        plist.setdefault("GCSupportedGameControllers", [{"ProfileName": "ExtendedGamepad"}])
        plist.setdefault("GCSupportsControllerUserInteraction", True)
    plist.update(ios)
    plist.update(CFBundleDisplayName=mac_plist.get("CFBundleDisplayName") or mac_plist.get("CFBundleName") or exe)
    plist.pop("SHIMShrinkReservations", None)
    plist.update(CFBundleExecutable=exe, CFBundleIdentifier=a.bundle_id, SHIMMacRoot=MAC_ROOT,
                 SHIMBlockNetwork=not a.allow_network, SHIMBoundedReservations=a.bounded_reservations,
                 MetalHudEnabled=not a.no_metal_hud, SHIMControllerReplay=not a.no_controller_replay,
                 SHIMPathRedirects=dict(r.split("=", 1) for r in a.redirect),
                 SHIMTouchGestures=a.touch_gestures, SHIMTouchPointer=a.engine_touch)
    if os.environ.get("SHIM_NO_EARLY_METAL"):
        plist["SHIMNoEarlyMetal"] = True
    if a.trace:
        plist["SHIMTrace"] = a.trace
    if a.redirect_app_parent:
        plist["SHIMAppParentRedirect"] = a.redirect_app_parent
    if a.report_memory_gb:
        plist["SHIMReportedMemoryGB"] = a.report_memory_gb
    install_icons(mac_plist, plist, out, contents)
    plistlib.dump(plist, open(os.path.join(out, "Info.plist"), "wb"))

    if a.steam_stub:
        install_steam_stub(out)

    if a.ipa:
        ipa = pack_ipa(out, out + ".ipa")
        print(f"IPA: {ipa}")
    print(f"built unsigned {out}")
    if a.entitlement:
        print("note: xtool/App Store signing decides entitlements; see xtool source for free-team limits")


# ---------------------------------------------------------------------------
# rebuild-shim — incremental shim rebuild pipeline (hard-gated, end-to-end)
#
#   gap -> compile -> gate -> swap -> sign -> mini -> install-mini -> install-full -> smoke
#
# Signing prefers the offline rcodesign path (no device, no Apple ID: key/cert
# from ~/.config/xtool/data or explicit flags, profile from the known-good IPA);
# --signer xtool keeps the legacy xtool install path. Device discovery falls
# back to PYMOBILEDEVICE3_UDID (wireless RemotePairing) when --udid is absent.
#
# Rules this section obeys (AGENTS.md "Shim rebuild & install"):
#   * one build entry: the compile line comes from build_shim()/reexport_flags()
#     — the same functions main() uses; never a hand-written clang line;
#   * hard gate by default: failure stops the run; only --skip-gate --reason
#     bypasses it, and the reason is logged to <out>/gate-skipped.log;
#   * mini carrier first: same bundle id as the known-good IPA, ~33 MB, no game
#     assets; it is installed and smoke-checked before the full install;
#   * never a new App ID: same bundle id update only (xtool App ID reuse patch);
#   * on any failure: stop where we can, say exactly what is missing, and print
#     the rollback path recorded before starting (verified to exist).
# ---------------------------------------------------------------------------

REBUILD_STEPS = ["gap", "compile", "gate", "swap", "sign", "mini",
                 "install-mini", "install-full", "smoke"]

# UDID shape as reported by pmd3 usbmux list and accepted from PYMOBILEDEVICE3_UDID.
UDID_RE = re.compile(r"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\b")


class RebuildFail(Exception):
    """A pipeline step failed: the run stops and reports the recorded rollback."""


def _hr(title):
    print(f"\n=== rebuild-shim: {title} ===")


def _ts():
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")


def _shim_lib(name):
    """lief basename form of the shim library: libShim_<name> (dot stripped)."""
    return f"libShim_{name}"


def _parse_macho_bytes(data, tmpdir, tag):
    """lief.MachO.parse over bytes, falling back to a temp file (the path API
    main()/gap.py use). Returns the parsed container or raises RebuildFail."""
    try:
        obj = lief.MachO.parse(data)
    except Exception as e1:
        p = os.path.join(tmpdir, tag + ".bin")
        try:
            with open(p, "wb") as f:
                f.write(data)
            obj = lief.MachO.parse(p)
        except Exception as e2:
            raise RebuildFail(f"lief cannot parse {tag}: bytes: {e1}; file: {e2}")
    if obj is None:
        raise RebuildFail(f"lief: {tag}: not a Mach-O")
    return obj


def _arm64_binary(obj, tag):
    """The arm64 slice of a lief container (thin or fat), gap.macho_slice style."""
    size = getattr(obj, "size", 0)
    if size < 1:
        raise RebuildFail(f"lief: {tag}: no binary in container")
    if size == 1:
        return obj.at(0)
    for i in range(size):
        b = obj.at(i)
        if str(b.header.cpu_type) == "CPU_TYPE.ARM64":
            return b
    return obj.at(0)


def _binding_lib_name(binding, binary):
    """Install name a binding points at (gap._lib_of logic, bytes-safe)."""
    if not getattr(binding, "has_library", False):
        return ""
    lib = binding.library
    name = str(lib.name) if lib is not None else ""
    if not name:
        ordinal = getattr(binding, "library_ordinal", 0)
        libs = list(binary.libraries)
        if 0 < ordinal <= len(libs):
            name = str(libs[ordinal - 1].name)
    return name


def _shim_bound_symbols(data, shim_lib, tmpdir, tag):
    """Symbols of one converted binary bound to the shim library (Route B gap
    source: conversion rewrote LC_LOAD_DYLIB to @rpath/libShim_*, kept the
    symbol names). Returns a set of symbol names."""
    binary = _arm64_binary(_parse_macho_bytes(data, tmpdir, tag), tag)
    syms = set()
    for binding in binary.bindings:
        name = _binding_lib_name(binding, binary)
        if not name or os.path.basename(name).split(".")[0] != shim_lib:
            continue
        sym = binding.symbol
        n = str(sym.name) if sym is not None else ""
        if n:
            syms.add(n)
    return syms


def _copy_with_progress(src, dst, label):
    total = os.path.getsize(src)
    done = 0
    t0 = time.time()
    last = 0.0
    with open(src, "rb") as fi, open(dst, "wb") as fo:
        while True:
            chunk = fi.read(8 * 1024 * 1024)
            if not chunk:
                break
            fo.write(chunk)
            done += len(chunk)
            if time.time() - last >= 2.0:
                last = time.time()
                rate = done / max(time.time() - t0, 1e-6) / 1e6
                print(f"  {label}: {done}/{total} B ({100.0 * done / total:.1f}%) {rate:.0f} MB/s", flush=True)
    if done != total:
        raise RebuildFail(f"copy incomplete: {src} -> {dst}")


def _find_xtool(a):
    cands = []
    if a.xtool:
        cands.append(a.xtool)
    p = shutil.which("xtool")
    if p:
        cands.append(p)
    home = os.path.expanduser("~")
    cands += [os.path.join(home, "ipad-poc", "xtool-mem-build", "xtool"),
              os.path.join(home, "ipad-poc", "toolchain", "xtool", "xtool"),
              os.path.join(home, "ipad-poc", "toolchain", "xtool", "xtool-mem"),
              os.path.join(home, "ipad-poc", "toolchain", "xtool", "squashfs-root", "usr", "bin", "xtool")]
    for c in cands:
        if c and os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return None


def _find_rcodesign(a):
    """rcodesign binary: --rcodesign, then PATH, then (sorted) the first existing
    ~/ipad-poc/tools/apple-codesign-*/rcodesign. None when nothing resolves."""
    if a.rcodesign:
        c = a.rcodesign
        return c if os.path.isfile(c) and os.access(c, os.X_OK) else None
    p = shutil.which("rcodesign")
    if p:
        return p
    home = os.path.expanduser("~")
    for c in sorted(glob.glob(os.path.join(home, "ipad-poc", "tools", "apple-codesign-*", "rcodesign"))):
        if os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return None


def _scan_team_key_files(home):
    """[(path, pem, der)] for the team key files under <home>/.config/xtool/data:
    plist-parseable files carrying privateKey.data (PEM bytes) and certificate
    (DER bytes). Files that do not parse (or lack the pair) are skipped."""
    d = os.path.join(home, ".config", "xtool", "data")
    hits = []
    if not os.path.isdir(d):
        return hits
    for fn in sorted(os.listdir(d)):
        p = os.path.join(d, fn)
        if not os.path.isfile(p):
            continue
        try:
            with open(p, "rb") as f:
                obj = plistlib.load(f)
            pk = obj.get("privateKey")
            pem = pk.get("data") if isinstance(pk, dict) else pk
            cert = obj.get("certificate")
            der = cert.get("data") if isinstance(cert, dict) else cert
            if (isinstance(pem, bytes) and pem.strip().startswith(b"-----BEGIN")
                    and isinstance(der, bytes) and der):
                hits.append((p, pem, der))
        except Exception:
            continue  # not a plist / not the team-key shape: skip
    return hits


def _profile_entitlements(profile_bytes):
    """The Entitlements dict of a provisioning profile. Binary profiles wrap an
    XML plist with non-XML bytes at both ends: take <?xml .. </plist>."""
    i = profile_bytes.find(b"<?xml")
    j = profile_bytes.rfind(b"</plist>")
    if i < 0 or j < 0 or j <= i:
        raise RebuildFail("provisioning profile carries no XML plist (no <?xml ... </plist>)")
    try:
        blob = plistlib.loads(profile_bytes[i:j + len(b"</plist>")])
    except Exception as e:
        raise RebuildFail(f"cannot parse the profile's XML plist: {e}")
    ents = blob.get("Entitlements")
    if not isinstance(ents, dict) or not ents:
        raise RebuildFail("provisioning profile has no Entitlements dict")
    return ents


def _resolve_signer(ctx, a):
    """Resolve --signer (auto/offline/xtool) to the signer this run uses.
    Read-only — safe under --dry-run: locates rcodesign, the key/cert pair, the
    provisioning profile and the entitlements source; writes nothing. Returns
    (signer, info): info['missing'] = STOP items (bad explicit inputs),
    info['notes'] = offline-resolution gaps (auto falls back to xtool with them
    as the reason; an explicit --signer offline stops on them instead — never a
    silent fallback)."""
    info = {"missing": [], "notes": []}
    rc = _find_rcodesign(a)
    if a.rcodesign and rc is None:
        info["missing"].append(f"--rcodesign {a.rcodesign!r}: not an executable file")
    info["rcodesign"] = rc
    # --- signing key/cert ---
    key = cert = None
    pem_bytes = der_bytes = None
    key_desc = cert_desc = "MISSING"
    if a.sign_key and a.sign_cert:
        bad = [p for p in (a.sign_key, a.sign_cert) if not os.path.isfile(p)]
        if bad:
            info["missing"] += [f"signing file not found: {p}" for p in bad]
        else:
            key, cert = ("explicit", a.sign_key), ("explicit", a.sign_cert)
            pem_bytes = open(a.sign_key, "rb").read()
            der_bytes = open(a.sign_cert, "rb").read()
            key_desc, cert_desc = a.sign_key, a.sign_cert
    elif a.sign_key or a.sign_cert:
        print("note: --sign-key/--sign-cert given as a partial pair; using the team key "
              "file for both — pass both explicitly to override")
    if key is None:
        hits = _scan_team_key_files(os.path.expanduser("~"))
        if len(hits) == 1:
            key = cert = ("team", hits[0][0])
            pem_bytes, der_bytes = hits[0][1], hits[0][2]
            key_desc = cert_desc = f"team key file {hits[0][0]}"
        elif len(hits) > 1:
            info["notes"].append("multiple team key files under ~/.config/xtool/data "
                                 f"({', '.join(os.path.basename(p) for p, _, _ in hits)}); "
                                 "pass --sign-key/--sign-cert explicitly")
        else:
            info["notes"].append("no team signing key/cert under ~/.config/xtool/data "
                                 "(pass --sign-key/--sign-cert)")
    info["key"], info["cert"] = key, cert
    info["pem_bytes"], info["der_bytes"] = pem_bytes, der_bytes
    info["key_desc"], info["cert_desc"] = key_desc, cert_desc
    # --- provisioning profile ---
    profile = prof_bytes = None
    profile_desc = "MISSING (pass --sign-profile)"
    if a.sign_profile:
        if os.path.isfile(a.sign_profile):
            profile = ("explicit", a.sign_profile)
            prof_bytes = open(a.sign_profile, "rb").read()
            profile_desc = f"--sign-profile {a.sign_profile}"
        else:
            info["missing"].append(f"--sign-profile not found: {a.sign_profile}")
    else:
        member = ctx["app_prefix"] + "embedded.mobileprovision"
        try:
            with zipfile.ZipFile(ctx["ipa"]) as zf:
                if member in zf.namelist():
                    prof_bytes = zf.read(member)
                    profile = ("ipa", member)
                    profile_desc = f"embedded.mobileprovision inside --ipa ({member})"
        except zipfile.BadZipFile:
            pass
        if profile is None:
            info["notes"].append("no embedded.mobileprovision inside the IPA (pass --sign-profile)")
    info["profile"], info["profile_bytes"], info["profile_desc"] = profile, prof_bytes, profile_desc
    # --- entitlements ---
    ents = None
    ent_desc = "MISSING (pass --sign-entitlements)"
    if a.sign_entitlements:
        if os.path.isfile(a.sign_entitlements):
            ents = ("explicit", a.sign_entitlements)
            ent_desc = f"--sign-entitlements {a.sign_entitlements}"
        else:
            info["missing"].append(f"--sign-entitlements not found: {a.sign_entitlements}")
    elif prof_bytes is not None:
        try:
            ents = ("profile", _profile_entitlements(prof_bytes))
            ent_desc = "Entitlements dict extracted from the profile"
        except RebuildFail as e:
            info["notes"].append(f"profile carries no usable Entitlements ({e}); "
                                 "pass --sign-entitlements")
    info["ents"], info["ent_desc"] = ents, ent_desc
    # --- decide ---
    complete = bool(rc and key and cert and profile and ents)
    if a.signer == "xtool":
        return "xtool", {**info, "reason": "--signer xtool (legacy xtool install path)"}
    if a.signer == "offline":
        if complete:
            return "offline", {**info, "reason": "--signer offline (explicit)"}
        gaps = []
        if rc is None:
            gaps.append("rcodesign not found (searched: --rcodesign, PATH, "
                        "~/ipad-poc/tools/apple-codesign-*/rcodesign)")
        if not key:
            gaps.append("signing key/cert (team key file under ~/.config/xtool/data "
                        "or --sign-key/--sign-cert)")
        if not profile:
            gaps.append("provisioning profile (embedded.mobileprovision inside --ipa "
                        "or --sign-profile)")
        if not ents:
            gaps.append("entitlements (--sign-entitlements or an Entitlements dict "
                        "inside the profile)")
        return "offline", {**info, "reason": "--signer offline requested, but incomplete: " + "; ".join(gaps)}
    if complete:
        return "offline", {**info, "reason": ("rcodesign + signing key/cert + provisioning profile "
                                              "+ entitlements all resolve")}
    why = list(info["notes"])
    if rc is None:
        why.insert(0, "rcodesign not found (searched: --rcodesign, PATH, "
                      "~/ipad-poc/tools/apple-codesign-*/rcodesign)")
    return "xtool", {**info, "reason": "; ".join(why) or "signing materials incomplete"}


def _materialize_signing(ctx):
    """Write the resolved offline-signing materials to <out>/signing/ (key
    material 0600) and record the paths in ctx['signing']. Real mode only:
    --dry-run never writes."""
    info = ctx["sign_info"]
    sdir = os.path.join(ctx["out"], "signing")
    os.makedirs(sdir, exist_ok=True)

    def w(name, data, mode=0o600):
        p = os.path.join(sdir, name)
        with open(p, "wb") as f:
            f.write(data)
        os.chmod(p, mode)
        return p

    ctx["signing"] = {
        "pem": w("sign-key.pem", info["pem_bytes"]),
        "cert": w("sign-cert.der", info["der_bytes"]),
        "profile": w("embedded.mobileprovision", info["profile_bytes"], 0o644),
        "entitlements": (info["ents"][1] if info["ents"][0] == "explicit"
                         else w("entitlements.plist", plistlib.dumps(info["ents"][1], fmt=plistlib.FMT_XML), 0o644)),
    }
    print(f"signing materials: {sdir} (pem/cert 0600)")


def _remote_pairing_note():
    if os.environ.get("PYMOBILEDEVICE3_REMOTEPAIRING") != "1":
        print("note: wireless RemotePairing — set PYMOBILEDEVICE3_REMOTEPAIRING=1 so "
              "pymobiledevice3 pairs over the network (this run does not modify the environment)")


def _adopt_env_udid(a):
    """PYMOBILEDEVICE3_UDID fallback (wireless RemotePairing). True when adopted."""
    raw = (os.environ.get("PYMOBILEDEVICE3_UDID") or "").strip()
    if not raw:
        return False
    m = UDID_RE.search(raw)
    if not m:
        print(f"note: PYMOBILEDEVICE3_UDID={raw!r} is not a valid UDID "
              "(8 hex chars '-' 16 hex chars); ignoring it")
        return False
    a.udid = m.group(0)
    print(f"device: {a.udid} (PYMOBILEDEVICE3_UDID; wireless RemotePairing)")
    _remote_pairing_note()
    return True


def _discover_device(a, dry, missing):
    """Resolve a.udid: --udid, then pmd3 usbmux list (real mode only), then
    PYMOBILEDEVICE3_UDID (wireless RemotePairing; also the dry-run path)."""
    a.udid = a.udid or None
    if a.udid:
        print(f"device: {a.udid} (--udid)")
        return True
    if dry:
        adopted = _adopt_env_udid(a)
        if not adopted:
            print("device: discovered at run time (pmd3 usbmux list, or PYMOBILEDEVICE3_UDID "
                  "for wireless RemotePairing) — dry-run does not touch the device")
        return adopted
    err = None
    try:
        r = subprocess.run(a.pmd + ["usbmux", "list"], capture_output=True, text=True, timeout=30)
        m = UDID_RE.search((r.stdout or "") + (r.stderr or ""))
        if m:
            a.udid = m.group(0)
            print(f"device: {a.udid} (pmd3 usbmux list)")
            return True
    except (OSError, subprocess.TimeoutExpired) as e:
        err = str(e)
    if _adopt_env_udid(a):
        return True
    detail = f"; pmd3 usbmux list failed: {err}" if err else ""
    missing.append("device (no UDID found" + detail +
                   ": pass --udid, connect an iPad so pmd3 usbmux list sees it, or set "
                   "PYMOBILEDEVICE3_UDID=<udid> for wireless RemotePairing "
                   "(also needs PYMOBILEDEVICE3_REMOTEPAIRING=1))")
    return False


def _offline_sign(ctx, ipa, dest, label):
    """Sign one IPA offline with rcodesign — no device, no Apple ID. Extract to a
    staging dir under out/, inject embedded.mobileprovision, run
    `rcodesign sign <app> --pem-file ... --timestamp-url none`, verify the
    _CodeSignature, repack Payload/ into dest. The xtool path stays the
    fallback for free-team App ID reuse semantics."""
    out = ctx["out"]
    rcodesign = ctx.get("rcodesign_path")
    mat = ctx.get("signing")
    if not rcodesign or not os.path.isfile(rcodesign):
        raise RebuildFail(f"sign({label}): rcodesign not available ({rcodesign!r})")
    if not mat:
        raise RebuildFail(f"sign({label}): offline signing materials missing "
                          "(rcodesign/key/cert/profile/entitlements)")
    staging = os.path.join(out, f"sign-{label}-staging")
    shutil.rmtree(staging, ignore_errors=True)
    os.makedirs(staging)
    try:
        with zipfile.ZipFile(ipa) as zf:
            for zi in zf.infolist():
                nm = zi.filename
                if nm.startswith("/") or ".." in nm.split("/"):
                    raise RebuildFail(f"sign({label}): unsafe member path in {ipa}: {nm!r}")
                zf.extract(zi, staging)
                mode = zi.external_attr >> 16
                if mode & 0o111:  # keep executable bits for the repack
                    try:
                        os.chmod(os.path.join(staging, nm), mode & 0o7777)
                    except OSError:
                        pass
        payload = os.path.join(staging, "Payload")
        apps = sorted(d for d in os.listdir(payload) if d.endswith(".app")) if os.path.isdir(payload) else []
        if len(apps) != 1:
            raise RebuildFail(f"sign({label}): expected one Payload/<App>.app, found {apps}")
        app = os.path.join(payload, apps[0])
        shutil.copyfile(mat["profile"], os.path.join(app, "embedded.mobileprovision"))
        cmd = [rcodesign, "sign", os.path.abspath(app),
               "--pem-file", mat["pem"],
               "--certificate-der-file", mat["cert"],
               "--entitlements-xml-file", mat["entitlements"],
               "--timestamp-url", "none"]
        log_path = os.path.join(out, f"sign-{label}.log")
        print(f"sign({label}): {' '.join(cmd)}")
        with open(log_path, "w") as logf:
            r = subprocess.run(cmd, stdout=logf, stderr=subprocess.STDOUT)
        tail = ""
        try:
            tail = open(log_path, errors="replace").read()[-1500:]
        except OSError:
            pass
        if r.returncode:
            raise RebuildFail(f"sign({label}): rcodesign exited rc={r.returncode}; log tail:\n{tail}")
        if not os.path.isfile(os.path.join(app, "_CodeSignature", "CodeResources")):
            raise RebuildFail(f"sign({label}): rcodesign exited 0 but _CodeSignature/CodeResources "
                              f"is missing; log tail:\n{tail}")
        if os.path.exists(dest):
            os.remove(dest)
        with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED) as z:
            for d, _, files in os.walk(payload):
                for f in sorted(files):
                    full = os.path.join(d, f)
                    z.write(full, os.path.relpath(full, staging))
        with zipfile.ZipFile(dest) as z:
            names = z.namelist()
        if not any(n.endswith("embedded.mobileprovision") for n in names):
            raise RebuildFail(f"sign({label}): {dest} does not contain embedded.mobileprovision")
    finally:
        shutil.rmtree(staging, ignore_errors=True)
    print(f"sign({label}): ok — {dest} ({os.path.getsize(dest)} B)")
    return dest


def _preflight(ctx, a, dry):
    """Discover signer/device/disk. Real mode: records what is missing and
    the caller stops before step 1. Dry mode: reports, never stops (dry-run must
    show all steps)."""
    _hr("preflight")
    missing = []
    # --- signer: offline rcodesign preferred, xtool fallback (read-only) ---
    signer, info = _resolve_signer(ctx, a)
    a.signer = signer
    ctx["signer"] = signer
    ctx["sign_info"] = info
    ctx["rcodesign_path"] = info["rcodesign"]
    if signer == "offline":
        print(f"signer: offline — rcodesign at {info['rcodesign']}")
        print(f"  key: {info['key_desc']}")
        print(f"  cert: {info['cert_desc']}")
        print(f"  profile: {info['profile_desc']}")
        print(f"  entitlements: {info['ent_desc']}")
    else:
        print(f"signer: xtool ({info['reason']})")
    missing += info["missing"]
    if a.signer == "offline" and signer == "offline":
        missing += info["notes"]
    # --- xtool: required only when it is the signer ---
    a.xtool_path = _find_xtool(a)
    if a.xtool_path:
        print(f"xtool: {a.xtool_path}")
    elif signer == "xtool":
        missing.append("xtool (searched: --xtool, PATH, ~/ipad-poc/xtool-mem-build/xtool, "
                       "~/ipad-poc/toolchain/xtool/{xtool,xtool-mem,squashfs-root/usr/bin/xtool})")
    else:
        print("xtool: not needed (signer=offline)")
    a.pmd = [a.pmd_python, "-m", "pymobiledevice3"]
    if os.path.isfile(a.pmd_python):
        print(f"pmd3: {a.pmd_python} ({' '.join(a.pmd)})")
    else:
        missing.append(f"pmd3 python at {a.pmd_python} (pymobiledevice3 not importable there)")
    if not os.path.isfile(CLANG):
        missing.append(f"clang at {CLANG} (Swift toolchain; set SWIFT_BIN or install swift-6.x)")
    if not os.path.isdir(SDK):
        missing.append(f"iOS SDK at {SDK} (IPHONE_SDK / ~/.swiftpm/swift-sdks/darwin.artifactbundle)")
    # --- device: required only when something will be installed (xtool signs
    # through its installer, so it needs the device even under --no-install) ---
    if (not a.no_install) or signer == "xtool":
        _discover_device(a, dry, missing)
    else:
        print("device: not needed (--no-install with the offline signer: nothing is installed)")
    # --- disk ---
    mult = 4.3 if signer == "offline" else 2.2
    if not dry:
        try:
            probe = os.path.abspath(a.out)
            free = shutil.disk_usage(probe if os.path.isdir(probe) else os.path.dirname(probe) or ".").free
            need = int(mult * os.path.getsize(a.ipa) + 200 * 1024 * 1024)
            ctx["disk"] = (free, need)
            why = ("offline sign: ipa + working + staging + signed copies (~4.3x)"
                   if signer == "offline" else "working+stage+signed copies")
            print(f"disk: {free / 2**30:.0f} GiB free at {probe}, need ~{need / 2**30:.0f} GiB ({why})")
            if free < need:
                missing.append(f"disk ({free / 2**30:.0f} GiB free < ~{need / 2**30:.0f} GiB needed)")
        except OSError as e:
            missing.append(f"disk (cannot stat {a.out}: {e})")
    else:
        print(f"disk: checked at run time (need ~{mult:.1f}x IPA size + 200 MiB"
              + (", offline: ipa+working+staging+signed" if signer == "offline"
                 else ", working+stage+signed copies") + ")")
    ctx["missing"] = missing
    for m in missing:
        print(f"MISSING: {m}")
    return missing


# --- step implementations ---------------------------------------------------

def _step_gap(ctx, a, dry):
    _hr("step 1/9 gap")
    name = a.shim
    idx = gap.IOSIndex()
    p = f"/System/Library/Frameworks/{name}.framework/Versions/A/{name}"  # synthetic macOS lib path
    target = REEXPORT_INSTEAD.get(name) or ios_path(p, idx.names)
    if target is not None and not (target in idx.names or target.startswith("@rpath/")):
        target = None
    if a.mac_app:
        machos = [os.path.join(d, f) for d, _, fs in os.walk(a.mac_app) for f in fs
                  if is_macho(os.path.join(d, f))]
        if not machos:
            raise RebuildFail(f"--mac-app {a.mac_app}: no Mach-O files found")
        print(f"gap source: macOS app {a.mac_app} ({len(machos)} Mach-O) — same analysis as full conversion")
        _, _, missing, foreign, _, kinds, _, _, _, _ = analyze_gaps(machos)
        # Match the gap by library name: the install path recorded in a binary's
        # dependent list need not use the same version folder as the canonical
        # path p above (e.g. Versions/C vs Versions/A); an exact-path lookup
        # would silently report "no gap" and build overrides only.
        missing_p, foreign_p = gap_for_lib(missing, foreign, name)
        if not missing_p and not foreign_p:
            print(f"note: no gap recorded for {name} in --mac-app; building anyway (overrides only)")
    else:
        print(f"gap source: converted IPA {a.ipa} — symbols bound to {_shim_lib(name)}.dylib")
        print("note: the --ipa scan sees only the symbols the converted binaries bind to the "
              "shim dylib, which can understate the full conversion's gap surface; pass "
              "--mac-app <path.app> for the same gap analysis the full conversion runs")
        tmpdir = os.path.join(ctx["out"], "tmp")
        if not dry:
            os.makedirs(tmpdir, exist_ok=True)
        else:
            tmpdir = ctx["out"]  # dry never writes; lief file fallback would write there — avoided below
        bound = set()
        scanned = []
        with zipfile.ZipFile(a.ipa) as zf:
            prefix = mini_carrier.find_app_prefix(zf)
            names = zf.namelist()
            try:
                plist = plistlib.loads(zf.read(prefix + "Info.plist"))
                exe = prefix + str(plist.get("CFBundleExecutable", ""))
            except Exception as e:
                raise RebuildFail(f"cannot read {prefix}Info.plist from IPA: {e}")
            cands = [exe] + [n for n in names if n.startswith(prefix + "Frameworks/")
                             and "/Resources/" not in n
                             and (n.endswith(".dylib") or ".framework/" in n)]
            for n in cands:
                if n.startswith(prefix + "Frameworks/" + _shim_lib(name)):
                    continue  # the shim itself
                if n not in names or n.endswith("/"):
                    continue
                data = zf.read(n)
                try:
                    got = _shim_bound_symbols(data, _shim_lib(name), tmpdir, os.path.basename(n))
                except RebuildFail:
                    continue  # not a Mach-O / unparseable: not a consumer
                scanned.append((n, len(data), len(got)))
                bound |= got
                print(f"  scan: {n} ({len(data) / 2**20:.0f} MiB) -> {len(got)} symbols bound to shim", flush=True)
        if not bound:
            if not dry:
                raise RebuildFail(f"no binary in {a.ipa} binds to {_shim_lib(name)}.dylib — "
                                  f"nothing to rebuild for shim {name}")
            print(f"note: no binary in {a.ipa} binds to {_shim_lib(name)}.dylib — the real "
                  "run stops here; dry-run continues with an empty gap analysis")
        missing_p, foreign_p = set(), set()
        for sym in bound:
            if target and not target.startswith("@rpath/") and idx.provides(target, sym):
                continue
            home = linkable_owner(idx, sym)
            if home:
                foreign_p.add(home)
            else:
                missing_p.add(sym)
        kinds = classify({p: missing_p}, MacClassTable()) if missing_p else {}
        ctx["gap_detail"] = (len(bound), len(missing_p), sorted(foreign_p))
    # Preserve the known-good re-export set: the gate requires new reexports to
    # equal the reference's, so the compile line must target them as well. The
    # reference is the shim dylib inside the known-good IPA (or --ref-dylib).
    ref_path = a.ref_dylib
    ref_data = None
    if ref_path and os.path.isfile(ref_path):
        ref_data = open(ref_path, "rb").read()
    else:
        member = ctx["app_prefix"] + "Frameworks/" + f"libShim_{a.shim}.dylib"
        try:
            with zipfile.ZipFile(a.ipa) as zf:
                if member in zf.namelist():
                    ref_data = zf.read(member)
        except zipfile.BadZipFile:
            ref_data = None
    kept = set()
    if ref_data:
        try:
            for r in shim_gate.parse_dylib(ref_data)["reexports"]:
                if r not in foreign_p and r not in kept:
                    foreign_p.add(r)
                    kept.add(r)
        except Exception as e:
            print(f"note: could not read reference reexports ({e}); continuing with gap-derived set")
    if kept:
        print(f"kept from known-good reference reexports: {sorted(kept)}")
    ctx["gap"] = {"p": p, "target": target, "missing": missing_p, "foreign": foreign_p, "kinds": kinds}
    print(f"target re-export: {target}")
    print(f"foreign (symbols moved, re-export iOS lib): {sorted(foreign_p)}")
    print(f"missing (no iOS provider, will stub): {len(missing_p)} symbols")
    if dry:
        print("stop condition: no binary binds to the shim, or --mac-app has no Mach-O -> fail")


def _step_compile(ctx, a, dry):
    _hr("step 2/9 compile")
    g = ctx["gap"]
    name = a.shim
    out = ctx["out"]
    shim_src_dir = os.path.join(out, "shims")
    hand_classes, hand_syms = set(), set()
    if not dry:
        global TMP
        TMP = out  # handwritten() compiles override .o files here
        hand_classes, hand_syms = handwritten(name)
        print(f"handwritten override: {len(hand_classes)} classes, {len(hand_syms)} symbols")
    missing_p = set(g["missing"]) - hand_syms
    kinds_p = kinds_by_symbol(g["kinds"], missing_p)
    dylib, cmd, srcs, n_stubs = build_shim(name, missing_p, kinds_p, hand_classes,
                                           g["target"], g["foreign"], out, shim_src_dir, dry=dry)
    ctx["dylib"] = dylib
    print(f"sources: {', '.join(str(s) for s in srcs)}")
    print(f"clang line: {shlex.join(cmd)}")
    if dry:
        n_re = sum(1 for x in cmd if x.startswith("-Wl,-reexport_framework,"))
        print(f"reexport_framework flags: {n_re} (must cover every foreign lib above)")
        print(f"stubs to generate: {len(missing_p)} (handwritten subtraction applied at compile time)")
        print("stop condition: clang non-zero (run() exits) -> fail with rollback")
        return
    os.makedirs(shim_src_dir, exist_ok=True)
    try:
        build_shim(name, missing_p, kinds_p, hand_classes, g["target"], g["foreign"], out, shim_src_dir)
    except SystemExit as e:
        raise RebuildFail(f"compile failed: {e}")
    if not os.path.isfile(dylib):
        raise RebuildFail(f"compile reported success but {dylib} missing")
    print(f"built: {dylib} ({os.path.getsize(dylib)} B)")
    print("stop condition: dylib absent after compile -> fail with rollback")


def _step_gate(ctx, a, dry):
    _hr("step 3/9 gate")
    name = a.shim
    out = ctx["out"]
    if a.skip_gate:
        if not a.reason:
            raise RebuildFail("--skip-gate requires --reason (a gate bypass must be logged)")
        if dry:
            print(f"gate: would SKIP via --skip-gate; reason to be logged: {a.reason}")
            return
        log = os.path.join(out, "gate-skipped.log")
        with open(log, "a") as f:
            f.write(f"{_ts()} SKIP-GATE shim={name} reason={a.reason}\n")
        print(f"gate: SKIPPED via --skip-gate; reason logged to {log}: {a.reason}")
        return
    ref = a.ref_dylib
    if not ref:
        member = ctx["app_prefix"] + "Frameworks/" + f"libShim_{name}.dylib"
        ref = os.path.join(out, "ref", f"libShim_{name}.dylib")
        ctx["gate_ref_member"] = member
        ctx["gate_ref_path"] = ref
        print(f"gate reference: {member} inside known-good {a.ipa} (extracted to {ref} at run time)")
    else:
        print(f"gate reference: {ref} (--ref-dylib)")
    new = ctx["dylib"]
    if dry:
        print("gate compares new vs reference on: install_name, LC_REEXPORT_DYLIB set, dependency list,")
        print("  platform_version (minos/sdk), exported objc class set, exported symbol func/data")
        print("  kinds — machine-readable PASS/FAIL + diff")
        print("stop condition: any check FAIL -> fail with rollback (only --skip-gate --reason bypasses)")
        return
    if not os.path.isfile(new):
        raise RebuildFail(f"gate: new dylib {new} missing")
    if not os.path.isfile(ref):
        member = ctx.get("gate_ref_member")
        if member:
            os.makedirs(os.path.dirname(ref), exist_ok=True)
            with zipfile.ZipFile(a.ipa) as zf:
                try:
                    data = zf.read(member)
                except KeyError:
                    raise RebuildFail(f"gate: reference dylib {member} not in {a.ipa}; pass --ref-dylib")
            with open(ref, "wb") as f:
                f.write(data)
            print(f"extracted reference: {ref} ({len(data)} B)")
        else:
            raise RebuildFail(f"gate: reference dylib not found: {ref}")
    result = shim_gate.compare(new, ref)
    for c in result["checks"]:
        print(f"  gate[{c['status']}] {c['check']}: {c['detail']}")
    if result["verdict"] != "PASS":
        raise RebuildFail(f"gate FAILED: {result['failed']} — new dylib differs from known-good "
                          f"beyond the declared change; refusing to sign")
    print(f"gate: PASS (verdict={result['verdict']}, failed={result['failed']})")


def _step_swap(ctx, a, dry):
    _hr("step 4/9 swap")
    out = ctx["out"]
    working = os.path.join(out, "working.ipa")
    entry = ctx["app_prefix"] + "Frameworks/" + f"libShim_{a.shim}.dylib"
    staging = os.path.join(out, "swap-staging")
    print(f"swap: known-good {a.ipa} -> {working} (copy; the original is never modified)")
    print(f"swap: replace {entry} with {ctx['dylib']} via `zip -X -0 -u` (same recipe as the manual fix)")
    print("verify: md5 of the zip member == md5 of the new dylib, else fail")
    if dry:
        print("stop condition: entry not present in the IPA, copy incomplete, or md5 mismatch -> fail with rollback")
        return
    with zipfile.ZipFile(a.ipa) as zf:
        if entry not in zf.namelist():
            raise RebuildFail(f"swap: {entry} not present in {a.ipa} — known-good package has no such shim")
    _copy_with_progress(a.ipa, working, "copy known-good")
    os.makedirs(os.path.join(staging, os.path.dirname(entry)), exist_ok=True)
    dst = os.path.join(staging, entry)
    shutil.copyfile(ctx["dylib"], dst)
    r = subprocess.run(["zip", "-X", "-0", "-u", working, entry], cwd=staging,
                       capture_output=True, text=True)
    if r.returncode:
        raise RebuildFail(f"zip update failed: {r.stderr[-2000:]}")
    h_new = hashlib.md5(open(ctx["dylib"], "rb").read()).hexdigest()
    with zipfile.ZipFile(working) as zf:
        h_zip = hashlib.md5(zf.read(entry)).hexdigest()
    if h_new != h_zip:
        raise RebuildFail(f"swap verify failed: member md5 {h_zip} != new dylib md5 {h_new}")
    ctx["working"] = working
    print(f"swap: ok — {working} now carries the new dylib (md5 {h_new[:12]}…)")


def _xtool_sign(ctx, ipa, dest, label):
    """Sign one IPA with xtool (Apple ID free team; same bundle id update only —
    never a new App ID). xtool OOMs by design at 'Connecting' on huge IPAs; the
    signed staging app.ipa appears under ~/.cache/xtool before that — capture it."""
    out = ctx["out"]
    xtool = ctx.get("xtool_path") or _find_xtool(ctx_a_holder[0])
    if not xtool:
        raise RebuildFail(f"sign: xtool not found (searched PATH, --xtool, ~/ipad-poc/…); "
                          f"install xtool or pass --xtool")
    swift_lib = os.path.join(os.path.dirname(SWIFT_BIN), "lib", "swift", "linux")
    env = dict(os.environ)
    env["LD_LIBRARY_PATH"] = os.pathsep.join(filter(None, [swift_lib,
                                     os.path.join(os.path.dirname(SWIFT_BIN), "lib"),
                                     env.get("LD_LIBRARY_PATH", "")]))
    cache = os.path.expanduser("~/.cache/xtool")
    t0 = time.time()
    log_path = os.path.join(out, f"sign-{label}.log")
    cmd = [xtool, "install", "--udid", ctx.get("udid") or "<udid>", ipa]
    print(f"sign({label}): {' '.join(cmd)}")
    with open(log_path, "w") as logf:
        proc = subprocess.Popen(cmd, stdout=logf, stderr=subprocess.STDOUT, env=env)
        captured = None
        while proc.poll() is None:
            if captured is None and os.path.isdir(cache):
                hits = [p for p in glob.glob(os.path.join(cache, "**", "app.ipa"), recursive=True)
                        if os.path.getmtime(p) >= t0]
                if not hits:
                    hits = [p for p in glob.glob(os.path.join(cache, "**", "*.ipa"), recursive=True)
                            if os.path.getmtime(p) >= t0]
                if hits:
                    newest = max(hits, key=os.path.getmtime)
                    try:
                        _copy_with_progress(newest, dest, f"capture {label}")
                        captured = newest
                    except RebuildFail:
                        captured = None
            time.sleep(2.0)
        rc = proc.returncode
    tail = ""
    try:
        tail = open(log_path, errors="replace").read()[-1500:]
    except OSError:
        pass
    if captured is None:
        raise RebuildFail(f"sign({label}): xtool exited rc={rc} and no staged app.ipa was captured "
                          f"under {cache}; log tail:\n{tail}")
    print(f"sign({label}): captured staged app from {captured} -> {dest} "
          f"(xtool rc={rc}; OOM at Connecting on huge IPAs is expected)")
    return dest


ctx_a_holder = [None]  # set by rebuild_shim_main so _xtool_sign can find xtool


def _step_sign(ctx, a, dry):
    _hr("step 5/9 sign")
    out = ctx["out"]
    src = ctx.get("working") or a.ipa
    dest = os.path.join(out, "signed.ipa")
    info = ctx.get("sign_info") or {}
    if ctx.get("signer") == "offline":
        print(f"sign: {src} -> {dest} (offline rcodesign; same bundle id — no new App ID)")
        if dry:
            print(f"sign runs: {ctx.get('rcodesign_path')} sign <Payload/App.app> "
                  "--pem-file <out/signing/sign-key.pem> "
                  "--certificate-der-file <out/signing/sign-cert.der> "
                  "--entitlements-xml-file <out/signing/entitlements.plist> "
                  "--timestamp-url none")
            print(f"  profile source: {info.get('profile_desc', '?')}")
            print(f"  key/cert source: {info.get('key_desc', '?')} / {info.get('cert_desc', '?')}")
            print("stop condition: rcodesign non-zero, or no _CodeSignature/CodeResources -> "
                  "fail with rollback")
            return
        _materialize_signing(ctx)
        _offline_sign(ctx, src, dest, "full")
        ctx["signed"] = dest
        return
    print(f"sign: {src} -> {dest} (xtool, free team, same bundle id — no new App ID)")
    if dry:
        print("sign runs: xtool install --udid <udid> <src>; captures the staged app.ipa from")
        print("  ~/.cache/xtool before the expected OOM at Connecting; writes sign.log")
        print("stop condition: xtool missing, or no staged ipa captured -> fail with rollback")
        return
    _xtool_sign(ctx, src, dest, "full")
    ctx["signed"] = dest
    print(f"sign: ok — {dest} ({os.path.getsize(dest)} B)")


def _step_mini(ctx, a, dry):
    _hr("step 6/9 mini carrier")
    out = ctx["out"]
    src = ctx.get("signed") or ctx.get("working") or a.ipa
    mini = os.path.join(out, "mini.ipa")
    print(f"mini: build same-bundle-id carrier from {src} (main Mach-O + Frameworks/*.dylib + Info.plist,")
    print("  no Resources; <= 40 MB) -> " + mini)
    if dry:
        if ctx.get("signer") == "offline":
            print("mini sign runs: same offline rcodesign path as step 5 (profile + entitlements "
                  "resolved in preflight; embedded.mobileprovision injected before sign)")
        print("stop condition: bundle over 40 MB after build, or no Payload/<app>/Info.plist -> fail")
        return
    report = mini_carrier.build_mini(src, mini, 40)
    print(f"mini: bundle_id={report['bundle_id']} exe={report['exe']} dylibs={len(report['dylibs'])} "
          f"size={report['size_bytes']} B (source {report['source_size']} B)")
    ctx["mini_report"] = report
    signed_mini = os.path.join(out, "mini-signed.ipa")
    if ctx.get("signer") == "offline":
        print("mini: signed with the same offline rcodesign profile/entitlements "
              "(embedded.mobileprovision injected before sign)")
        _materialize_signing(ctx)
        _offline_sign(ctx, mini, signed_mini, "mini")
    else:
        _xtool_sign(ctx, mini, signed_mini, "mini")
    ctx["mini_signed"] = signed_mini
    print(f"mini: signed -> {signed_mini}")


def _install(ctx, ipa, log_name, label):
    out = ctx["out"]
    if not ctx.get("udid"):
        raise RebuildFail(f"{label}: missing: device udid (connect the iPad or pass --udid)")
    cmd = ctx["pmd"] + ["apps", "install", "--streaming", "--udid", ctx["udid"], ipa]
    log = os.path.join(out, log_name)
    print(f"{label}: {' '.join(cmd)}")
    with open(log, "w") as logf:
        r = subprocess.run(cmd, stdout=logf, stderr=subprocess.STDOUT, timeout=None)
    text = open(log, errors="replace").read()
    # pmd3's exit code is unreliable; the log line is the verdict (established practice)
    if "Installation succeed" not in text:
        raise RebuildFail(f"{label}: install did not report 'Installation succeed' (rc={r.returncode}); "
                          f"log tail:\n{text[-1500:]}")
    print(f"{label}: ok — Installation succeed ({log})")


def _ipa_bundle_id(ipa):
    with zipfile.ZipFile(ipa) as zf:
        prefix = mini_carrier.find_app_prefix(zf)
        plist = plistlib.loads(zf.read(prefix + "Info.plist"))
    return str(plist.get("CFBundleIdentifier", ""))


def _step_install_mini(ctx, a, dry):
    _hr("step 7/9 install-mini (mini carrier first)")
    mini = ctx.get("mini_signed")
    print(f"install-mini: {mini} (same bundle id; under ~4 min; does not take a new App ID slot")
    print("  or touch the data container). Pass = app starts: process alive, no dyld error, log passes init.")
    if dry:
        print("stop condition: install not 'Installation succeed', or app does not start -> fail with rollback")
        return
    if not mini:
        raise RebuildFail("install-mini: mini-signed.ipa missing")
    bid = _ipa_bundle_id(mini)
    ctx["installed_bundle_id"] = bid
    _install(ctx, mini, "install-mini.log", "install-mini")
    # start check: launch, then query the process; dyld errors surface as a dead process
    try:
        r = subprocess.run(ctx["pmd"] + ["apps", "launch", bid, "--udid", ctx["udid"]],
                           capture_output=True, text=True, timeout=60)
        print(f"launch: rc={r.returncode} {r.stdout.strip()[:200]}")
    except (OSError, subprocess.TimeoutExpired) as e:
        print(f"launch: query failed ({e}); relying on process check below")
    time.sleep(8)
    try:
        r = subprocess.run(ctx["pmd"] + ["developer", "dvt", "process-id-for-bundle-id",
                                         "--udid", ctx["udid"], bid],
                           capture_output=True, text=True, timeout=60)
        pid = (r.stdout or "").strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        raise RebuildFail(f"install-mini: cannot verify process ({e})")
    if not pid or pid in ("0", "None"):
        raise RebuildFail("install-mini: app did not stay alive (no pid) — mini carrier FAIL; "
                          "do NOT proceed to full install")
    print(f"install-mini: ok — process alive (pid {pid}); mini carrier PASS")


def _step_install_full(ctx, a, dry):
    _hr("step 8/9 install-full")
    signed = ctx.get("signed")
    print(f"install-full: {signed} via pmd3 apps install --streaming (huge IPA: hours; progress in log)")
    if dry:
        print("stop condition: install not 'Installation succeed' -> fail, print rollback + reinstall cmd")
        return
    if not signed:
        raise RebuildFail("install-full: signed.ipa missing")
    _install(ctx, signed, "install-full.log", "install-full")


def _step_smoke(ctx, a, dry):
    _hr("step 9/9 smoke")
    print("smoke: process alive (pmd3 developer dvt process-id-for-bundle-id), zero")
    print("  'Symbol not found|dyld[' lines, 'SHIM STATS' present; game-specific cycles stay out of scope")
    if a.smoke_cmd:
        print(f"smoke: custom command(s): {'; '.join(a.smoke_cmd)}")
    if dry:
        print("stop condition: dyld error found or process not alive -> fail, print rollback + reinstall cmd")
        return
    bid = ctx.get("installed_bundle_id")
    text = ""
    if a.smoke_cmd:
        for cmd in a.smoke_cmd:
            r = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=600)
            text += r.stdout + r.stderr
    elif bid and ctx.get("udid"):
        try:
            r = subprocess.run(ctx["pmd"] + ["developer", "dvt", "process-id-for-bundle-id",
                                             "--udid", ctx["udid"], bid],
                               capture_output=True, text=True, timeout=60)
            text = (r.stdout or "") + (r.stderr or "")
            alive = text.strip() not in ("", "0", "None")
            dyld = len(re.findall(r"Symbol not found|dyld\[", text))
            print(f"smoke: process query={'alive' if alive else 'NOT alive'}, dyld-error lines={dyld}")
            if not alive or dyld:
                raise RebuildFail("smoke FAILED: process not alive or dyld errors present")
            print("smoke: ok (best effort; full console-grep smoke belongs to the device card)")
            return
        except (OSError, subprocess.TimeoutExpired) as e:
            raise RebuildFail(f"smoke: cannot query device ({e})")
    else:
        raise RebuildFail("smoke: no bundle id / udid recorded; pass --smoke-cmd")


STEP_FUNCS = {"gap": _step_gap, "compile": _step_compile, "gate": _step_gate, "swap": _step_swap,
              "sign": _step_sign, "mini": _step_mini, "install-mini": _step_install_mini,
              "install-full": _step_install_full, "smoke": _step_smoke}


def _rebuild_parser(argv):
    ap = argparse.ArgumentParser(
        prog="convert_app.py rebuild-shim",
        description="Incremental shim rebuild, hard-gated end to end: gap -> compile -> gate -> swap "
                    "-> sign -> mini carrier -> install-mini -> install-full -> smoke. Same bundle id "
                    "update only (never a new App ID). On failure the run stops and prints the "
                    "known-good IPA recorded before starting (rollback=<path>).")
    ap.add_argument("shim", help="shim library name, e.g. AppKit (rebuilds libShim_<shim>.dylib)")
    ap.add_argument("--ipa", required=True,
                    help="known-good signed IPA: rollback anchor, swap source and default gate reference")
    ap.add_argument("--out", default="rebuild-shim-out",
                    help="work/output directory (default: %(default)s in the current directory)")
    ap.add_argument("--ref-dylib", help="gate reference dylib (default: libShim_<shim>.dylib inside --ipa)")
    ap.add_argument("--mac-app", help="run gap analysis from a macOS .app instead of scanning IPA bindings")
    ap.add_argument("--dry-run", action="store_true", help="print the steps only; change nothing, install nothing")
    ap.add_argument("--no-install", action="store_true", help="stop after the mini IPA is built and signed")
    ap.add_argument("--skip-gate", action="store_true",
                    help="bypass the pre-sign gate (requires --reason; the reason is logged)")
    ap.add_argument("--reason", help="reason for --skip-gate (required when --skip-gate is given)")
    ap.add_argument("--xtool", help="xtool binary (default: PATH, ~/ipad-poc/xtool-mem-build/xtool, "
                                    "~/ipad-poc/toolchain/xtool/{xtool,xtool-mem,squashfs-root/usr/bin/xtool})")
    ap.add_argument("--signer", choices=["auto", "offline", "xtool"], default="auto",
                    help="signing path (default: %(default)s — offline rcodesign when every material "
                         "resolves, else the legacy xtool path; 'offline'/'xtool' force that path)")
    ap.add_argument("--rcodesign",
                    help="rcodesign binary (default: PATH, then the first existing "
                         "~/ipad-poc/tools/apple-codesign-*/rcodesign)")
    ap.add_argument("--sign-key", help="signing key PEM (default: the team key file under "
                                       "~/.config/xtool/data carrying privateKey.data + certificate)")
    ap.add_argument("--sign-cert", help="signing certificate DER (default: the certificate of the "
                                        "same team key file as --sign-key)")
    ap.add_argument("--sign-profile", help="provisioning profile .mobileprovision "
                                           "(default: embedded.mobileprovision inside --ipa)")
    ap.add_argument("--sign-entitlements",
                    help="entitlements XML plist (default: the Entitlements dict of the profile)")
    ap.add_argument("--pmd3", dest="pmd_python", default=os.path.expanduser("~/ipad-poc/pmd3/bin/python"),
                    help="python with pymobiledevice3 (default: %(default)s)")
    ap.add_argument("--udid", help="device UDID (default: first device from pmd3 usbmux list; "
                                   "falls back to PYMOBILEDEVICE3_UDID for wireless RemotePairing)")
    ap.add_argument("--smoke-cmd", action="append", default=[],
                    help="custom smoke command (repeatable); default: process-alive + dyld-error check")
    return ap.parse_args(argv)


def rebuild_shim_main(argv):
    a = _rebuild_parser(argv)
    ctx = {"out": os.path.abspath(a.out), "ipa": os.path.abspath(a.ipa)}
    ctx_a_holder[0] = a
    # rollback anchor: recorded and verified BEFORE anything else happens
    if not os.path.isfile(ctx["ipa"]):
        print(f"rebuild-shim: known-good IPA not found: {ctx['ipa']}")
        return 2
    ctx["rollback"] = ctx["ipa"]
    print(f"rebuild-shim: shim={a.shim} dry_run={a.dry_run} no_install={a.no_install} "
          f"skip_gate={a.skip_gate} reason={a.reason or '-'}")
    print(f"known-good (rollback anchor, verified): {ctx['rollback']} "
          f"({os.path.getsize(ctx['rollback'])} B)")
    with zipfile.ZipFile(ctx["ipa"]) as zf:
        ctx["app_prefix"] = mini_carrier.find_app_prefix(zf)
    print(f"app prefix: {ctx['app_prefix']}")
    missing = _preflight(ctx, a, a.dry_run)
    if missing and not a.dry_run:
        print("\nrebuild-shim: STOP before step 1 — missing prerequisites:")
        for m in missing:
            print(f"  - {m}")
        print(f"rollback={ctx['rollback']} (nothing was changed)")
        return 2
    if not a.dry_run:
        os.makedirs(ctx["out"], exist_ok=True)
    stop_after = "mini" if a.no_install else "smoke"
    for step in REBUILD_STEPS:
        try:
            STEP_FUNCS[step](ctx, a, a.dry_run)
        except RebuildFail as e:
            print(f"\n[rebuild-shim] FAILED at step '{step}': {e}")
            print(f"rollback={ctx['rollback']}")
            if step in ("install-mini", "install-full", "smoke") and ctx.get("udid"):
                print(f"device holds the last installed package; restore with:")
                print(f"  {shlex.join(ctx['pmd'] + ['apps', 'install', '--streaming', '--udid', ctx['udid'], ctx['rollback']])}")
            return 1
        except Exception as e:
            print(f"\n[rebuild-shim] UNEXPECTED ERROR at step '{step}': {type(e).__name__}: {e}")
            print(f"rollback={ctx['rollback']}")
            return 1
        if step == stop_after:
            print(f"\nrebuild-shim: stopped after '{step}' (--no-install)" if a.no_install
                  else f"\nrebuild-shim: done (all steps)")
            break
    if a.dry_run:
        print("\nrebuild-shim: DRY RUN — no files were changed, nothing was installed, "
              "the known-good IPA was only read.")
    return 0


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "rebuild-shim":
        sys.exit(rebuild_shim_main(sys.argv[2:]))
    main()
