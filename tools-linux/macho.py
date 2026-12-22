"""Mach-O helpers for the Linux port (pure Python + LIEF, no macOS tools)."""
import struct
from pathlib import Path

import lief

CPU_TYPE_ARM64 = 0x0100000C


def align_string_pool(path):
    """Align LC_SYMTAB strings using trailing padding before the code signature.

    Return whether the file changed. Refuse layouts requiring other data to move.
    (Verbatim from upstream tools/macho.py; the caller signs the modified binary again.)
    """
    path = Path(path)
    data = bytearray(path.read_bytes())
    if len(data) < 32 or data[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError("expected a thin little-endian Mach-O 64 binary")
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    end = 32 + sizeofcmds
    if end > len(data):
        raise ValueError("truncated Mach-O load commands")
    symtab = signature = linkedit = None
    offset = 32
    for _ in range(ncmds):
        if offset + 8 > end:
            raise ValueError("truncated Mach-O load command")
        cmd, size = struct.unpack_from("<II", data, offset)
        minimum = {2: 24, 0x1d: 16, 0x19: 72}.get(cmd, 8)
        if size < minimum or offset + size > end:
            raise ValueError("invalid Mach-O load command size")
        if cmd == 2:  # LC_SYMTAB
            symtab = offset
        elif cmd == 0x1d:  # LC_CODE_SIGNATURE
            signature = struct.unpack_from("<I", data, offset + 8)[0]
        elif cmd == 0x19 and data[offset + 8:offset + 24].rstrip(b"\0") == b"__LINKEDIT":
            linkedit = struct.unpack_from("<QQ", data, offset + 40)
        offset += size
    if symtab is None:
        return False
    stroff, strsize = struct.unpack_from("<II", data, symtab + 16)
    padding = -stroff % 8
    if not strsize or not padding:
        return False
    pool_end = stroff + strsize
    boundary = signature if signature is not None else len(data)
    # Only consume the alignment padding at the end of LINKEDIT's string pool.
    if (linkedit is None or stroff < max(end, linkedit[0])
            or boundary > min(len(data), sum(linkedit))
            or boundary != (pool_end + 7) // 8 * 8
            or pool_end + padding > boundary
            or any(data[pool_end:boundary])):
        raise ValueError(f"cannot align string pool using trailing padding: {path.name}")
    data[stroff + padding:pool_end + padding] = data[stroff:pool_end]
    data[stroff:stroff + padding] = bytes(padding)
    struct.pack_into("<I", data, symtab + 16, stroff + padding)
    path.write_bytes(data)
    return True


def thin_arm64(path):
    """Replace a fat Mach-O with its arm64 slice (bytes copied verbatim).

    Return True if the file was fat and got thinned, False if it was already thin.
    Raises ValueError if the file is fat but has no arm64 slice.
    """
    path = Path(path)
    data = path.read_bytes()
    if len(data) < 8:
        return False
    magic = data[:4]
    if magic == b"\xca\xfe\xba\xbe":
        endian, entry, fat64 = ">", 20, False
    elif magic == b"\xbe\xba\xfe\xca":
        endian, entry, fat64 = "<", 20, False
    elif magic == b"\xca\xfe\xba\xbf":
        endian, entry, fat64 = ">", 32, True
    elif magic == b"\xbf\xba\xfe\xca":
        endian, entry, fat64 = "<", 32, True
    else:
        return False
    nfat = struct.unpack_from(endian + "I", data, 4)[0]
    chosen = None
    for i in range(nfat):
        pos = 8 + i * entry
        if fat64:
            cputype, cpusubtype, offset, size, _align, _res = struct.unpack_from(endian + "IIQQII", data, pos)
        else:
            cputype, cpusubtype, offset, size, _align = struct.unpack_from(endian + "IIIII", data, pos)
        if cputype == CPU_TYPE_ARM64:
            base = cpusubtype & 0x00FFFFFF
            if chosen is None or base == 0:  # prefer the plain arm64 (subtype 0) slice
                chosen = (offset, size)
            if base == 0:
                break
    if chosen is None:
        raise ValueError(f"no arm64 slice: {path}")
    offset, size = chosen
    sliced = data[offset:offset + size]
    if sliced[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError(f"arm64 slice is not a thin 64-bit little-endian Mach-O: {path}")
    path.write_bytes(sliced)
    return True


def set_ios_build(path, minos=(17, 0, 0), sdk=(27, 1, 0)):
    """Retag LC_BUILD_VERSION as iOS and drop the old code signature (LIEF)."""
    path = str(path)
    fat = lief.MachO.parse(path)
    if fat is None or fat.size != 1:
        raise ValueError(f"{path}: expected a thin Mach-O after thinning")
    binary = fat.at(0)
    if str(binary.header.cpu_type) != "CPU_TYPE.ARM64":
        raise ValueError(f"{path}: not arm64 ({binary.header.cpu_type})")
    if not binary.has_build_version:
        raise ValueError(f"{path}: no LC_BUILD_VERSION (Linux port needs a modern linker)")
    bv = binary.build_version
    bv.platform = lief.MachO.BuildVersion.PLATFORMS.IOS
    bv.minos = list(minos)
    bv.sdk = list(sdk)
    if binary.has_code_signature:
        binary.remove_signature()
    binary.write(path)
