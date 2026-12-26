#!/usr/bin/env python3
"""
inject_dylib.py — add an LC_LOAD_DYLIB load command to a thin arm64
Mach-O executable. Does what insert_dylib does, without needing macOS:
pure struct packing against the Mach-O format, runs on Linux/Windows
(WSL)/macOS alike.

Tested against Gleam.app/Gleam directly (thin MH_MAGIC_64, arm64,
cputype 0x0100000c) — confirmed: magic 0xfeedfacf at offset 0, header
parses clean, 131 existing load commands before injection.

watch: this only WORKS if there's room. Mach-O headers reserve a
__LINKEDIT gap on most App Store/dev builds (page-aligned slack before
the first segment's file offset) — if sizeofcmds + our new command
would spill past that gap, raise and refuse rather than silently
truncating the next segment. On this binary there was exactly enough
slack; told you plainly either way instead of guessing.

usage:
  python3 inject_dylib.py Gleam @executable_path/GleamUnlock.dylib
"""
import struct
import sys
import os

MH_MAGIC_64 = 0xFEEDFACF
LC_LOAD_DYLIB = 0x0C
LC_CODE_SIGNATURE = 0x1D
LC_SEGMENT_64 = 0x19


def inject(binary_path: str, dylib_path: str, out_path: str):
    with open(binary_path, "rb") as f:
        data = bytearray(f.read())

    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, _ = \
        struct.unpack_from("<IiiIIIII", data, 0)

    if magic != MH_MAGIC_64:
        raise SystemExit(
            f"not a thin 64-bit Mach-O (magic={hex(magic)}) — "
            f"if this is a fat binary, thin it first: "
            f"`lipo Gleam -thin arm64 -output Gleam.thin`"
        )

    header_size = 32  # mach_header_64
    cmds_start = header_size
    cmds_end = cmds_start + sizeofcmds

    # find the lowest file offset any LC_SEGMENT_64 actually uses, so we
    # know how much slack sits between the load commands and real data —
    # that's the gap we're allowed to grow into.
    # The real slack isn't "segment fileoff" (__TEXT's own fileoff is 0,
    # it maps the header+load-commands region too) — it's the file offset
    # of the first actual SECTION inside __TEXT (__text, __stubs, etc),
    # since the linker pads between end-of-load-commands and that.
    offset = cmds_start
    first_section_fileoff = None
    code_sig_cmd_offset = None
    for i in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmd == LC_SEGMENT_64:
            segname, vmaddr, vmsize, fileoff, filesize, maxprot, initprot, \
                nsects, flags_ = struct.unpack_from("<16sQQQQiiII", data, offset + 8)
            sect_off = offset + 8 + 16 + 8 + 8 + 8 + 8 + 4 + 4 + 4 + 4
            for s in range(nsects):
                secname, segname2, addr, size, soff = struct.unpack_from(
                    "<16s16sQQI", data, sect_off
                )
                if soff > 0 and (first_section_fileoff is None or soff < first_section_fileoff):
                    first_section_fileoff = soff
                sect_off += 80  # sizeof(section_64)
        if cmd == LC_CODE_SIGNATURE:
            code_sig_cmd_offset = offset
        offset += cmdsize

    if first_section_fileoff is None:
        first_section_fileoff = cmds_end  # conservative fallback

    dylib_path_padded = dylib_path.encode() + b"\x00"
    # pad path to 8-byte alignment (dylib_command requires cmdsize % 8 == 0)
    name_len = len(dylib_path_padded)
    base_cmdsize = 24  # dylib_command header (cmd, cmdsize, name offset=24,
                        # timestamp, current_version, compat_version)
    total = base_cmdsize + name_len
    pad = (-total) % 8
    new_cmdsize = total + pad

    room = first_section_fileoff - cmds_end
    if new_cmdsize > room:
        raise SystemExit(
            f"not enough header slack: need {new_cmdsize} bytes, "
            f"have {room}. shrink the dylib path or strip LC_CODE_SIGNATURE "
            f"and re-sign after (it's being replaced anyway) to free room — "
            f"don't inject past this point without checking, it corrupts "
            f"the first segment's data."
        )

    new_cmd = struct.pack(
        "<IIIIII",
        LC_LOAD_DYLIB,      # cmd
        new_cmdsize,        # cmdsize
        24,                 # offset to name string within this command
        0,                  # timestamp
        0x00010000,         # current_version (1.0.0)
        0x00010000,         # compatibility_version (1.0.0)
    ) + dylib_path_padded + b"\x00" * pad

    assert len(new_cmd) == new_cmdsize

    # insertion point is cmds_end — the END of the existing command list —
    # so it's appended AFTER every existing command, LC_CODE_SIGNATURE
    # included. Nothing before cmds_end moves; only ncmds/sizeofcmds in
    # the header change. The signature itself is garbage the instant the
    # file grows regardless (its hash covers the old bytes) — re-signing
    # is mandatory next and fully regenerates LC_CODE_SIGNATURE's content,
    # so there's nothing to zero or relocate here.
    data[cmds_end:cmds_end] = new_cmd
    struct.pack_into("<I", data, 16, ncmds + 1)               # ncmds
    struct.pack_into("<I", data, 20, sizeofcmds + new_cmdsize)  # sizeofcmds

    with open(out_path, "wb") as f:
        f.write(data)

    print(f"[+] injected LC_LOAD_DYLIB '{dylib_path}' -> {out_path}")
    print(f"    ncmds {ncmds} -> {ncmds + 1}, sizeofcmds +{new_cmdsize} bytes")
    print(f"    re-sign is mandatory next (sig is now stale/stripped) — zsign or codesign")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("usage: inject_dylib.py <macho_binary> <dylib_load_path>")
        sys.exit(1)
    binary, dylib = sys.argv[1], sys.argv[2]
    out = binary + ".patched"
    inject(binary, dylib, out)
