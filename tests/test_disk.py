#!/usr/bin/env python3
"""Tests for make_disk.py: the .d64 image it writes.

Builds images from made-up files (no assembler needed) and reads them back
the way a drive would: directory chain, file chains, BAM.

Checks that every file comes back byte for byte, that no sector belongs to
two chains, that the BAM agrees with what is on the disk, and that files
and the directory are laid out with the 1541's sector interleave rather
than in consecutive sectors.

Usage:
    python3 tests/test_disk.py
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import make_disk as md


def check(cond, what):
    assert cond, what
    print(f"ok: {what}")


def sector(img, t, s):
    off = md.sec_off(t, s)
    return img[off : off + 256]


def read_chain(img, t, s):
    """Follow a file's chain; return (data, [(track, sector), ...])."""
    data, chain = b"", []
    while t:
        assert (t, s) not in chain, f"chain loops at {t}/{s}"
        chain.append((t, s))
        sec = sector(img, t, s)
        t, s, body = sec[0], sec[1], sec[2:]
        data += body if t else body[: s - 1]
    return data, chain


def read_dir(img):
    """Return ([(name, track, sector, blocks)], [directory sectors])."""
    entries, secs = [], []
    t, s = md.DIR_TRACK, md.FIRST_DIR_SEC
    while t:
        secs.append(s)
        sec = sector(img, t, s)
        for slot in range(8):
            e = sec[2 + slot * 32 : 34 + slot * 32]
            if e[0]:
                name = bytes(b for b in e[3:19] if b != 0xA0).decode("ascii")
                entries.append((name, e[1], e[2], e[28] | (e[29] << 8)))
        t, s = sec[0], sec[1]
    return entries, secs


def bam_free(img, t):
    """Return (free count, set of free sectors) for a track."""
    off = md.sec_off(md.DIR_TRACK, md.BAM_SECTOR) + 4 + (t - 1) * 4
    bits = img[off + 1] | (img[off + 2] << 8) | (img[off + 3] << 16)
    return img[off], {s for s in range(md.SECTORS_PER_TRACK[t]) if bits >> s & 1}


def build(files, boot=False):
    disk = md.D64(name="test", disk_id="tt")
    if boot:
        disk.set_boot_sector(b"CBM" + bytes(253))
    for name, data in files:
        disk.add_prg(name, data)
    return bytes(disk._data)


def test_round_trip():
    sizes = [2, 3, 255, 256, 257, 254 * 21, 254 * 21 + 1, 9000, 4762, 700, 1]
    files = [
        (f"FILE{i}", bytes((i * 37 + j * 11) & 0xFF for j in range(n)))
        for i, n in enumerate(sizes * 2)
    ]
    img = build(files, boot=True)
    check(len(img) == md.D64_SIZE, "the image is a 35-track .d64")
    entries, dir_secs = read_dir(img)
    check([e[0] for e in entries] == [f[0] for f in files], "every file is listed")
    used = {(md.DIR_TRACK, md.BAM_SECTOR), (1, 0)}
    used |= {(md.DIR_TRACK, s) for s in dir_secs}
    ok_data = ok_blocks = True
    for (name, t, s, blocks), (_, data) in zip(entries, files):
        got, chain = read_chain(img, t, s)
        ok_data &= got == data
        ok_blocks &= blocks == len(chain)
        assert not used & set(chain), f"{name} shares a sector with another chain"
        assert all(ct != md.DIR_TRACK for ct, _ in chain), f"{name} on track 18"
        used |= set(chain)
    check(ok_data, "every file reads back byte for byte")
    check(ok_blocks, "block counts in the directory match the chains")
    for t in range(1, md.NUM_TRACKS + 1):
        count, free = bam_free(img, t)
        mine = {s for s in range(md.SECTORS_PER_TRACK[t]) if (t, s) not in used}
        assert free == mine and count == len(free), f"BAM wrong for track {t}"
    check(True, "the BAM marks exactly the sectors in use")
    check(
        dir_secs[:3] == [1, 4, 7] and len(dir_secs) == 3,
        "directory sectors are 3 apart (18/1, 18/4, 18/7)",
    )


def test_interleave():
    img = build([("BIG", bytes(254 * 30))])
    _, chain = read_chain(img, 1, 0)
    want = [(1, 10 * i % 21) for i in range(21)]
    check(chain[:21] == want, "a file's sectors are 10 apart round the track")
    check(
        chain[21:] == [(2, 10 * i % 21) for i in range(9)],
        "and it carries on from sector 0 of the next track",
    )
    # A second file starts in the lowest free sector and keeps the spacing
    # where it can.
    img = build([("A", bytes(254 * 3)), ("B", bytes(254 * 3))])
    _, a = read_chain(img, 1, 0)
    _, bt, bs, _ = read_dir(img)[0][1]
    _, b = read_chain(img, bt, bs)
    check(
        a == [(1, 0), (1, 10), (1, 20)] and b == [(1, 1), (1, 11), (1, 2)],
        "files sharing a track do not collide",
    )


def test_boot_sector_first():
    disk = md.D64()
    disk.add_prg("X", b"\x01\x08")
    try:
        disk.set_boot_sector(b"CBM" + bytes(253))
    except RuntimeError:
        check(True, "the boot sector is refused once track 1 sector 0 is taken")
    else:
        raise AssertionError("boot sector written over a file")


def main():
    test_round_trip()
    test_interleave()
    test_boot_sector_first()
    print("all disk image tests passed")


if __name__ == "__main__":
    main()
