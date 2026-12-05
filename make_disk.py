#!/usr/bin/env python3
"""
make_disk.py — Create a PETProject .d64 disk image.

No dependencies beyond the Python standard library.

Usage:
    python3 make_disk.py [--build-dir build] [--name petproject] [--id pp] output.d64

All PRG files found in --build-dir (editor.prg and all mod*.prg files) are
added automatically.  Pass --mega65 to build a MEGA65 image (editor_m65.prg
replaces editor.prg; modules are omitted).

C128: --c128-build-dir adds the C128 build (PETPROJECT128, MODASM128, ...)
alongside, or instead of, the C64 one, and --boot-sector writes a 256-byte
C128 boot sector (boot128.bin, assembled from boot128.asm) to track 1 sector 0
so a C128 autoboots into it.  One disk carries both builds: a C64 does
LOAD"*",8 and gets PETPROJECT; a C128 boots the sector, which loads
PETPROJECT128.
"""

import argparse
import os
import struct

# ── D64 geometry ─────────────────────────────────────────────────────────────

SECTORS_PER_TRACK = (
    [0]  # index 0 unused (tracks are 1-indexed)
    + [21] * 17  # tracks  1-17
    + [19] * 7  # tracks 18-24
    + [18] * 6  # tracks 25-30
    + [17] * 5  # tracks 31-35
)
NUM_TRACKS = 35
DIR_TRACK = 18
BAM_SECTOR = 0
FIRST_DIR_SEC = 1
# Sector interleave, as the 1541's own DOS lays files out.  A drive is not
# ready for the very next sector by the time it has handed one over, so with
# consecutive sectors every block of a LOAD waits most of a revolution.
FILE_INTERLEAVE = 10
DIR_INTERLEAVE = 3
D64_SIZE = sum(SECTORS_PER_TRACK) * 256  # 174,848 bytes


def track_start(t):
    return sum(SECTORS_PER_TRACK[:t]) * 256


def sec_off(t, s):
    return track_start(t) + s * 256


# ── D64 class ─────────────────────────────────────────────────────────────────


class D64:
    def _init_bam(self):
        bam = bytearray(256)
        bam[0] = DIR_TRACK  # link to first dir sector
        bam[1] = FIRST_DIR_SEC
        bam[2] = 0x41  # DOS version 'A'
        bam[3] = 0x00

        for t in range(1, NUM_TRACKS + 1):
            ns = SECTORS_PER_TRACK[t]
            eoff = 4 + (t - 1) * 4
            if t == DIR_TRACK:
                # Only sectors 0 (BAM) and 1 (first dir sector) are used.
                # Sectors 2-18 are left free so CBM DOS can expand the
                # directory when the initial 8-slot sector fills up.
                # The DOS excludes track 18 from the "BLOCKS FREE" display
                # so these free sectors don't inflate the visible count.
                free_dir = ns - 2  # 17 free (sectors 2-18)
                dir_bits = ((1 << ns) - 1) & ~0x03  # bits 2-18 set, 0-1 clear
                bam[eoff] = free_dir
                bam[eoff + 1] = dir_bits & 0xFF
                bam[eoff + 2] = (dir_bits >> 8) & 0xFF
                bam[eoff + 3] = (dir_bits >> 16) & 0xFF
            else:
                bam[eoff] = ns
                bits = (1 << ns) - 1
                bam[eoff + 1] = bits & 0xFF
                bam[eoff + 2] = (bits >> 8) & 0xFF
                bam[eoff + 3] = (bits >> 16) & 0xFF

        # Disk name — padded with $A0
        nb = self._name.encode("ascii")
        bam[144:160] = nb + bytes([0xA0] * (16 - len(nb)))
        bam[160] = bam[161] = 0xA0
        # Disk ID
        ib = self._id.encode("ascii")
        bam[162:164] = ib + bytes([0xA0] * (2 - len(ib)))
        bam[164] = 0xA0
        bam[165:167] = b"2A"
        bam[167] = bam[168] = 0xA0

        base = sec_off(DIR_TRACK, BAM_SECTOR)
        self._data[base : base + 256] = bam

    # ── directory ───────────────────────────────────────────────────────────

    def _init_dir(self):
        """Initialise first directory sector (track 18 sector 1)."""
        dirsec = bytearray(256)
        dirsec[0] = 0x00  # no next sector (yet; expands automatically)
        dirsec[1] = 0xFF
        base = sec_off(DIR_TRACK, FIRST_DIR_SEC)
        self._data[base : base + 256] = dirsec

    def __init__(self, name="disk", disk_id="pp"):
        self._data = bytearray(D64_SIZE)
        self._name = name[:16].upper()
        self._id = disk_id[:2].upper()
        # Allocation cursor — the track files are being placed on
        self._alloc_track = 1

        self._init_bam()
        self._init_dir()

    # ── C128 boot sector ────────────────────────────────────────────────────

    def set_boot_sector(self, sector):
        """Write a C128 boot sector to track 1 sector 0.

        Must be called before any file is added: the allocator starts at
        track 1 sector 0, so the sector is claimed in the BAM here and the
        cursor moved past it.  ``sector`` is the raw 256-byte image the
        C128 KERNAL reads on reset (it must start with "CBM").
        """
        if len(sector) != 256:
            raise ValueError(f"boot sector must be 256 bytes, got {len(sector)}")
        if sector[:3] != b"CBM":
            raise ValueError('boot sector must start with "CBM"')
        if not self._bam_is_free(1, 0):
            raise RuntimeError("set_boot_sector must be called before adding files")
        self._bam_alloc(1, 0)
        self._wr(1, 0, 0, sector)

    # ── internal helpers ────────────────────────────────────────────────────

    def _rd(self, t, s, off, n=1):
        base = sec_off(t, s) + off
        return self._data[base : base + n]

    def _wr(self, t, s, off, buf):
        base = sec_off(t, s) + off
        self._data[base : base + len(buf)] = buf

    def _rb(self, t, s, off):
        return self._data[sec_off(t, s) + off]

    def _wb(self, t, s, off, v):
        self._data[sec_off(t, s) + off] = v & 0xFF

    # ── BAM ─────────────────────────────────────────────────────────────────

    def _bam_entry_offset(self, track):
        return sec_off(DIR_TRACK, BAM_SECTOR) + 4 + (track - 1) * 4

    def _bam_alloc(self, track, sector):
        """Mark a sector as allocated in the BAM."""
        eoff = self._bam_entry_offset(track)
        # Decrement free count
        self._data[eoff] -= 1
        # Clear bit
        bits = (
            self._data[eoff + 1]
            | (self._data[eoff + 2] << 8)
            | (self._data[eoff + 3] << 16)
        )
        bits &= ~(1 << sector)
        self._data[eoff + 1] = bits & 0xFF
        self._data[eoff + 2] = (bits >> 8) & 0xFF
        self._data[eoff + 3] = (bits >> 16) & 0xFF

    def _bam_free_count(self, track):
        return self._data[self._bam_entry_offset(track)]

    def _bam_is_free(self, track, sector):
        eoff = self._bam_entry_offset(track)
        return bool(self._data[eoff + 1 + sector // 8] & (1 << (sector % 8)))

    def _free_from(self, track, start):
        """First free sector on track at or after start, wrapping; or None."""
        ns = SECTORS_PER_TRACK[track]
        for i in range(ns):
            s = (start + i) % ns
            if self._bam_is_free(track, s):
                return s
        return None

    # ── sector allocation ───────────────────────────────────────────────────

    def _alloc_next(self, prev=None):
        """Allocate the next sector of a file; return (track, sector).

        prev is the file's previous sector, or None for its first.  A file
        continues FILE_INTERLEAVE sectors further round the same track (the
        first free one from there); it starts, or moves on when the track
        is full, at the lowest free sector of the next track with room.
        """
        if prev is not None and prev[0] == self._alloc_track:
            s = self._free_from(prev[0], prev[1] + FILE_INTERLEAVE)
            if s is not None:
                self._bam_alloc(prev[0], s)
                return prev[0], s
        while self._alloc_track <= NUM_TRACKS:
            t = self._alloc_track
            if t != DIR_TRACK:  # the directory track holds no file data
                s = self._free_from(t, 0)
                if s is not None:
                    self._bam_alloc(t, s)
                    return t, s
            self._alloc_track += 1
        raise RuntimeError("Disk full")

    def _alloc_dir_sector(self, prev):
        """Allocate a directory expansion sector on track 18.

        prev is the directory sector it will follow; the new one is the
        first free sector DIR_INTERLEAVE or more further round the track.
        """
        s = self._free_from(DIR_TRACK, prev + DIR_INTERLEAVE)
        if s is None:
            raise RuntimeError("Track 18 full — no room for more directory sectors")
        self._bam_alloc(DIR_TRACK, s)
        # Zero-init the new sector and mark it as the last
        base = sec_off(DIR_TRACK, s)
        self._data[base : base + 256] = bytearray(256)
        self._data[base] = 0x00
        self._data[base + 1] = 0xFF
        return s

    def _write_dir_entry(self, filename, first_t, first_s, num_blocks, ftype=0x82):
        """Write a directory entry, expanding into a new sector if needed."""
        dt, ds = DIR_TRACK, FIRST_DIR_SEC
        while True:
            base = sec_off(dt, ds)
            next_t = self._data[base]
            next_s = self._data[base + 1]
            # Scan for a free slot in this sector
            for slot in range(8):
                eoff = base + 2 + slot * 32
                if self._data[eoff] == 0:  # file type 0 = scratched/free
                    entry = bytearray(32)
                    entry[0] = ftype
                    entry[1] = first_t
                    entry[2] = first_s
                    nb = filename.upper().encode("ascii")[:16]
                    entry[3 : 3 + len(nb)] = nb
                    for i in range(len(nb), 16):
                        entry[3 + i] = 0xA0
                    struct.pack_into("<H", entry, 28, num_blocks)
                    self._data[eoff : eoff + 32] = entry
                    return
            # Sector is full — expand the directory if this is the last sector
            if next_t == 0:
                new_s = self._alloc_dir_sector(ds)
                self._data[base] = DIR_TRACK  # link to new sector
                self._data[base + 1] = new_s
                dt, ds = DIR_TRACK, new_s
            else:
                dt, ds = next_t, next_s

    # ── public API ──────────────────────────────────────────────────────────

    def add_prg(self, disk_name, file_data):
        """Add a PRG file.  file_data includes the 2-byte load address."""
        if not file_data:
            file_data = bytes(2)

        # Split into 254-byte chunks
        chunks = [file_data[i : i + 254] for i in range(0, len(file_data), 254)]
        if not chunks:
            chunks = [bytes(0)]

        # Allocate sectors
        sectors = []
        for _ in chunks:
            sectors.append(self._alloc_next(sectors[-1] if sectors else None))

        # Write sectors with chaining
        for i, (t, s) in enumerate(sectors):
            sec = bytearray(256)
            chunk = chunks[i]
            if i < len(sectors) - 1:
                nt, ns = sectors[i + 1]
                sec[0], sec[1] = nt, ns
            else:
                sec[0] = 0x00
                sec[1] = len(chunk) + 1  # used bytes in last sector
            sec[2 : 2 + len(chunk)] = chunk
            base = sec_off(t, s)
            self._data[base : base + 256] = sec

        self._write_dir_entry(
            disk_name, sectors[0][0], sectors[0][1], len(sectors), ftype=0x82
        )
        return len(sectors)

    def write(self, path):
        with open(path, "wb") as f:
            f.write(self._data)

    def show_dir(self):
        print(f'\n0 "{self._name:<16s}" {self._id}')
        dt, ds = DIR_TRACK, FIRST_DIR_SEC
        total = 0
        seen = set()
        while True:
            if (dt, ds) in seen:
                break
            seen.add((dt, ds))
            base = sec_off(dt, ds)
            for slot in range(8):
                e = self._data[base + 2 + slot * 32 : base + 2 + (slot + 1) * 32]
                ft = e[0]
                if ft == 0:
                    continue
                name = bytes(b for b in e[3:19] if b != 0xA0).decode(
                    "ascii", errors="?"
                )
                blks = struct.unpack_from("<H", e, 28)[0]
                ts = {0x82: "prg", 0x81: "seq", 0x83: "usr"}.get(ft, "???")
                print(f'  {blks:3d}  "{name}"  {ts}')
                total += blks
            next_t = self._data[base]
            if next_t == 0:
                break
            dt, ds = next_t, self._data[base + 1]
        free = sum(
            self._bam_free_count(t) for t in range(1, NUM_TRACKS + 1) if t != DIR_TRACK
        )
        print(f"{free} blocks free.\n")


# ── entry point ───────────────────────────────────────────────────────────────

# Modules to include: (filename in build dir, disk name used by the editor)
# Disk names must match the PETSCII strings in modules.asm's mod_fname_* tables.
# Modules in disk order.  Disk names must match the PETSCII strings in
# modules.asm's mod_fname_* tables exactly.
MODULES = [
    ("modasm.prg", "MODASM"),
    ("moddet.prg", "MODDET"),
    ("moddis.prg", "MODDIS"),
    ("moddsk.prg", "MODDSK"),
    ("modren.prg", "MODREN"),
    ("modtok.prg", "MODTOK"),
    ("modsfr.prg", "MODSFR"),
    ("modsct.prg", "MODSCT"),
    ("modscr.prg", "MODSCR"),
    ("modscrh.prg", "MODSCRH"),
]

# The C128 build's names carry a "128" suffix (modules.asm adds it under
# TARGET_C128) so both sets can share one disk.  No script runner on the C128.
C128_EDITOR_NAME = "PETPROJECT128"
MODULES_C128 = [
    (fname, diskname + "128")
    for fname, diskname in MODULES
    if fname not in ("modsct.prg", "modscr.prg", "modscrh.prg")
]


def main():
    ap = argparse.ArgumentParser(
        description="Create PETProject D64 with modules and editor"
    )
    ap.add_argument(
        "--mega65",
        help="Build MEGA65 image (uses editor_m65.prg; omits modules)",
        default=False,
        required=False,
        action="store_true",
    )
    ap.add_argument("output", help="Output .d64 path")
    ap.add_argument(
        "--build-dir",
        default=None,
        help="Build output directory.  When given, editor.prg and "
        "all mod*.prg files are added automatically.",
    )
    ap.add_argument(
        "--name", default="petproject", help="Disk name (default: petproject)"
    )
    ap.add_argument("--id", default="pp", help="Disk ID   (default: pp)")
    ap.add_argument(
        "--c128-build-dir",
        default=None,
        help="Directory holding the C128 build (TARGET=c128); its editor and "
        "modules are added as PETPROJECT128, MODASM128, ...",
    )
    ap.add_argument(
        "--boot-sector",
        default=None,
        help="256-byte C128 boot sector image (build/c128/boot128.bin) to "
        "write at track 1 sector 0 so a C128 autoboots the disk.",
    )
    args = ap.parse_args()

    disk = D64(name=args.name, disk_id=args.id)

    if args.boot_sector:
        with open(args.boot_sector, "rb") as f:
            disk.set_boot_sector(f.read())
        print(f"Boot sector: {args.boot_sector} → track 1 sector 0")

    def add(label, path, diskname):
        if not os.path.exists(path):
            print(f"  {'(skipped)':<10s}           missing: {path}")
            return
        with open(path, "rb") as f:
            data = f.read()
        blks = disk.add_prg(diskname, data)
        print(f"  {diskname:<10s} {blks:3d} blocks  ({len(data):5d} bytes)  ← {label}")

    print("Adding files:")

    # ── Editor first so LOAD"*",8,1 boots straight into the IDE ──────────────
    if args.build_dir:
        editor_prg = "editor_m65.prg" if args.mega65 else "editor.prg"
        add(editor_prg, os.path.join(args.build_dir, editor_prg), "PETPROJECT")

    # ── Modules ───────────────────────────────────────────────────────────────
    if args.build_dir and not args.mega65:
        print()
        for fname, diskname in MODULES:
            add(fname, os.path.join(args.build_dir, fname), diskname)

    # ── C128 build, after the C64 files so LOAD"*" on a C64 still boots ─────
    if args.c128_build_dir:
        print()
        add(
            "editor.prg (C128)",
            os.path.join(args.c128_build_dir, "editor.prg"),
            C128_EDITOR_NAME,
        )
        for fname, diskname in MODULES_C128:
            add(fname, os.path.join(args.c128_build_dir, fname), diskname)

    disk.write(args.output)
    print(f"\nWrote {args.output}")
    disk.show_dir()


if __name__ == "__main__":
    main()
