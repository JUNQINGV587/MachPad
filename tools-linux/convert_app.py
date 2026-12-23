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
import os
import plistlib
import re
import shutil
import subprocess
import sys
import zipfile
from collections import defaultdict

import lief

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import gap  # noqa: E402
from macho import align_string_pool, set_ios_build, thin_arm64  # noqa: E402
from objc_classes import MacClassTable  # noqa: E402
from toolchain import CLANG, IOS_LINK, IPHONE_SDK, LLVM_NM  # noqa: E402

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
        kind = kinds.get(sym, "func")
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


def main():
    global TMP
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
    ap.add_argument("--touch-gestures", choices=("native", "map"), default="native",
                    help="iPad touch gesture events the AppKit shim emits: native trackpad-like events, "
                         "or map pinch to the mouse wheel and two-finger drag to a left-button drag")
    ap.add_argument("--steam-stub", action="store_true",
                    help="replace bundled libsteam_api.dylib with a minimal offline stub (only for games the user owns)")
    a = ap.parse_args()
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
    exe = mac_plist["CFBundleExecutable"]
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

    # Build shims
    needs_shim |= {p for p in system_libs if overrides(lib_name(p))}
    hand = {p: handwritten(lib_name(p)) for p in needs_shim}
    for p in needs_shim:
        missing[p] -= hand[p][1]
    shim_dir = os.path.join(TMP, "shims"); os.makedirs(shim_dir, exist_ok=True)
    order = sorted(needs_shim, key=lambda p: lib_name(p) == "Cocoa")  # AppKit before Cocoa
    for p in order:
        name = lib_name(p)
        dylib = os.path.join(out, "Frameworks", f"libShim_{name}.dylib")
        src = os.path.join(shim_dir, f"Shim_{name}.m")
        open(src, "w").write(gen_stub_source(name, missing[p], {s: kinds[(p, s)] for s in missing[p]},
                                             hand[p][0]))
        srcs = [src, COMPAT] + overrides(name)
        cmd = [CLANG, "-fobjc-arc", "-fblocks", "-target", "arm64-apple-ios17.0", "-isysroot", SDK,
               "-dynamiclib", "-install_name", f"@rpath/libShim_{name}.dylib",
               "-Wno-incompatible-library-redeclaration",
               "-framework", "Foundation", "-framework", "UIKit", "-framework", "QuartzCore",
               "-framework", "CoreGraphics", "-framework", "Metal", "-framework", "GameController",
               *IOS_LINK]
        target = target_of(p)
        for t in [target] + sorted(foreign[p] - {target}):
            if not t:
                continue
            if t.startswith("@rpath/"):
                cmd += ["-Wl,-reexport_library," + os.path.join(out, "Frameworks", os.path.basename(t))]
            elif ".framework/" in t:
                cmd += ["-F" + SDK + os.path.dirname(t.split(".framework/")[0]), "-Wl,-reexport_framework," + lib_name(t)]
            else:
                cmd += ["-Wl,-reexport_library," + SDK + re.sub(r"\.dylib$", ".tbd", t)]
        run(*cmd, *srcs, "-o", dylib)
        print(f"shim {name}: {len(missing[p])} stubs, re-exports {[target] + sorted(foreign[p] - {target})}")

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
                 SHIMTouchGestures=a.touch_gestures)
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


if __name__ == "__main__":
    main()
