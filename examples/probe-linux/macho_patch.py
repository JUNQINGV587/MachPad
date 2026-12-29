#!/usr/bin/env python3
"""Retag a thin arm64 macOS Mach-O as iOS and rewrite dylib paths in place.
Replaces the macOS-side tooling (vtool + install_name_tool) of the probe build."""
import struct, sys

LC_LOAD_DYLIB = 0xC
LC_LOAD_WEAK_DYLIB = 0x18
LC_REEXPORT_DYLIB = 0x1F
LC_LAZY_LOAD_DYLIB = 0x20
LC_LOAD_UPWARD_DYLIB = 0x23
LC_BUILD_VERSION = 0x32
DYLIB_CMDS = (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LAZY_LOAD_DYLIB, LC_LOAD_UPWARD_DYLIB)
MH_MAGIC_64 = 0xFEEDFACF

def die(msg):
    sys.stderr.write("macho_patch: " + msg + "\n")
    sys.exit(1)

def rewrite_name(name):
    if "/Cocoa.framework/" in name:
        return "@executable_path/Frameworks/CocoaShim.framework/CocoaShim"
    if "/AppKit.framework/" in name:
        return "@executable_path/Frameworks/AppKitShim.framework/AppKitShim"
    if name.startswith("/System/Library/Frameworks/") and "/Versions/" in name:
        parts = name.split("/")
        fw = parts[4]
        fwname = fw[:-len(".framework")] if fw.endswith(".framework") else fw
        return "/System/Library/Frameworks/%s/%s" % (fw, fwname)
    return name

def main(path):
    data = bytearray(open(path, "rb").read())
    if struct.unpack_from("<I", data, 0)[0] != MH_MAGIC_64:
        die("not a thin little-endian 64-bit Mach-O: " + path)
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    off = 32
    endcmds = 32 + sizeofcmds
    patched_build = 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8 or off + cmdsize > endcmds:
            die("corrupt load commands")
        if cmd == LC_BUILD_VERSION:
            platform, minos, sdk, ntools = struct.unpack_from("<IIII", data, off + 8)
            print("LC_BUILD_VERSION platform=%d minos=0x%x sdk=0x%x ntools=%d" % (platform, minos, sdk, ntools))
            struct.pack_into("<II", data, off + 8, 2, 0x110000)      # iOS, 17.0
            struct.pack_into("<I", data, off + 16, 0x1b0100)         # SDK 27.1
            patched_build += 1
        elif cmd in DYLIB_CMDS:
            nameoff = struct.unpack_from("<I", data, off + 8)[0]
            start = off + nameoff
            end = data.index(b"\0", start)
            old = data[start:end].decode()
            new = rewrite_name(old)
            if new != old:
                b = new.encode() + b"\0"
                avail = cmdsize - nameoff
                if len(b) > avail:
                    die("in-place rewrite too long (%d > %d): %s -> %s" % (len(b), avail, old, new))
                data[start:off + cmdsize] = b + b"\0" * (avail - len(b))
                print("dylib: %s -> %s" % (old, new))
        off += cmdsize
    if patched_build != 1:
        die("expected exactly one LC_BUILD_VERSION, found %d" % patched_build)
    open(path, "wb").write(data)
    print("patched:", path)

if __name__ == "__main__":
    if len(sys.argv) != 2:
        die("usage: macho_patch.py <MachO>")
    main(sys.argv[1])
