#!/usr/bin/env python3
"""End-to-end tests for the editor's load / save / module paths.

Runs the real C64 editor (build/editor.prg) on an emulated 6502 (py65),
with the Kernal entry points stubbed by a small fake drive whose "disk"
is a dict of files.  Module loads go through the same stub, so the real
MODTOK / MODDET / MODDIS binaries from build/ run exactly as the editor
calls them.  Keys are scripted through GETIN.

Covers the ways a document or a file used to be lost:
  * a file larger than the buffer was truncated without a word and stayed
    a clean, named document (the next save replaced the original);
  * a text file whose first byte is a control code (an empty first line)
    was taken for a binary and disassembled;
  * a BASIC program whose listing is more than about half the buffer
    loaded but could not be saved;
  * a BASIC load without MODDET left token bytes flagged as BASIC;
  * F8 > Disassemble replaced an unsaved document without asking, and a
    disassembly kept the name of the file it was made from.

And behaviour around them: the cursor staying put across a save, what the
filename prompt accepts, and the disk utility's free-block count and SEQ
files.

And the screen: syntax colours, the one-row and cursor-only repaints
against a full redraw, sideways scrolling in steps, the settings popover
leaving the text's colours alone, and cycle budgets for the common keys;
and that a save, text or BASIC, only reads the buffer.

And editing as a whole: random sessions of typing, DEL, RETURN, cursor and
page keys against a model of the document (test_editing_against_a_model),
which is what checks the block moves of the gap and the partial scrolls.

And the code the popovers and status messages share: each setting changing
its own byte and wrapping, the module picker's box, line numbers written as
decimal (auto-numbering and the assembler's error line), and the size of
the buffer.

Usage:
    bash make_petproject.sh      # produces build/*.prg
    python3 tests/test_editor.py

Requires: pip install py65
"""

import random
import re
import sys
from pathlib import Path

from py65.devices.mpu6502 import MPU

REPO = Path(__file__).resolve().parent.parent
BUILD = REPO / "build"

SETLFS, SETNAM, OPEN, CLOSE = 0xFFBA, 0xFFBD, 0xFFC0, 0xFFC3
CHKIN, CHKOUT, CLRCHN = 0xFFC6, 0xFFC9, 0xFFCC
CHRIN, CHROUT, READST, GETIN, LOAD = 0xFFCF, 0xFFD2, 0xFFB7, 0xFFE4, 0xFFD5

KEY_STOP, KEY_RETURN, KEY_DOWN, KEY_UP = 0x03, 0x0D, 0x11, 0x91
KEY_LEFT, KEY_RIGHT, KEY_DEL, KEY_REDRAW = 0x9D, 0x1D, 0x14, 0x0C
KEY_F1, KEY_F2, KEY_F3, KEY_F4, KEY_F5, KEY_F8 = 0x85, 0x89, 0x86, 0x8A, 0x87, 0x8C

MODULES = ("MODTOK", "MODDET", "MODDIS", "MODDSK")


def symbols():
    syms = {}
    for line in (BUILD / "editor.dbg").read_text().splitlines():
        if line.startswith("sym"):
            m = re.search(r'name="([^"]+)".*?val=0x([0-9A-Fa-f]+)', line)
            if m:
                syms.setdefault(m.group(1), int(m.group(2), 16))
    return syms


SYM = symbols()
WB, WBE = SYM["work_buf"], SYM["work_buf_end"]


def screen_text(codes):
    codes = [c & 0x7F for c in codes]  # reverse video (the modal bar) reads the same
    return "".join(chr(c + 64) if 1 <= c <= 26 else chr(c) for c in codes)


class Editor:
    """The editor on a 6502 with a fake drive 8."""

    def __init__(self, files=None, modules=MODULES):
        self.mpu = MPU()
        self.mem = self.mpu.memory
        self.files = dict(files or {})
        for name in modules:
            self.files[name] = (BUILD / f"{name.lower()}.prg").read_bytes()
        self.loads = []  # names passed to Kernal LOAD (module loads)
        self.fail_after = None  # a write fails once a file holds this many bytes
        self.status_rows = set()  # every distinct status-row text seen
        self.drive_status = b"00, OK,00,00\r"  # the next read of channel 15
        self.st = 0
        self.lfs = (0, 0, 0)
        self.name = b""
        self.chan = {}  # lfn -> {"sa", "name", "data", "pos", "missing"}
        self.cin = self.cout = None
        prg = (BUILD / "editor.prg").read_bytes()
        load = prg[0] | (prg[1] << 8)
        self.mem[load : load + len(prg) - 2] = list(prg[2:])
        for a in range(0xE000, 0x10000):
            self.mem[a] = 0x60
        self.mem[0xBA] = 8  # booted from drive 8
        self.mem[0xDC01] = 0xFF  # keyboard matrix: no key down (MODASM reads STOP)
        self.mpu.pc, self.mpu.sp = load + 12, 0xFF
        self.keys([])  # run the cold start up to the first idle poll

    # ---- Kernal stubs ----------------------------------------------------
    def _open(self):
        lfn, _, sa = self.lfs
        name = self.name
        ch = {"sa": sa, "name": name, "pos": 0, "missing": False, "data": b""}
        if sa == 15:  # the error channel: read once, then the drive is OK again
            ch["data"] = self.drive_status
            self.drive_status = b"00, OK,00,00\r"
        elif sa == 1:
            ch["name"] = name.split(b":", 1)[1] if name.startswith(b"@") else name
            ch["data"] = bytearray()
        else:
            base = name.decode("latin1").partition(",")[0]  # drop ",type,mode"
            if base in self.files:
                ch["data"] = self.files[base]
            else:
                ch["missing"] = True
                self.drive_status = b"62,FILE NOT FOUND,00,00\r"
        self.chan[lfn] = ch
        self.st = 0

    def _chrin(self):
        ch = self.chan[self.cin]
        if ch["missing"] or ch["pos"] >= len(ch["data"]):
            self.st |= 0x42
            return 0x0D
        b = ch["data"][ch["pos"]]
        ch["pos"] += 1
        self.st = 0x40 if ch["pos"] == len(ch["data"]) else 0
        return b

    def _load(self):
        m, name = self.mpu, self.name.decode("latin1")
        self.loads.append(name)
        self._note_status()  # what the row says while the module loads
        if name not in self.files:
            m.a = 4
            return False
        prg = self.files[name]
        addr = prg[0] | (prg[1] << 8)
        self.mem[addr : addr + len(prg) - 2] = list(prg[2:])
        end = addr + len(prg) - 2
        m.x, m.y = end & 0xFF, end >> 8
        return True

    def _kernal(self, pc):
        """Emulate the Kernal call at pc; False = stop (GETIN, out of keys)."""
        m, mem = self.mpu, self.mem
        ok = True
        if pc == GETIN:
            ret = mem[0x100 + ((m.sp + 1) & 0xFF)] | (
                mem[0x100 + ((m.sp + 2) & 0xFF)] << 8
            )
            nxt = ret + 1
            # "jsr GETIN / bne <that jsr>" is a keyboard-buffer flush loop
            flush = (
                mem[nxt] == 0xD0 and nxt + 2 + ((mem[nxt + 1] ^ 0x80) - 0x80) == ret - 2
            )
            if flush:
                m.a = 0
            elif self._keys:
                m.a = self._keys.pop(0)
            else:
                return False
            m.p = (m.p & ~0x82) | (0x02 if m.a == 0 else 0) | (m.a & 0x80)
        elif pc == SETLFS:
            self.lfs = (m.a, m.x, m.y)
        elif pc == SETNAM:
            addr = m.x | (m.y << 8)
            self.name = bytes(mem[addr : addr + m.a])
        elif pc == OPEN:
            self._open()
        elif pc == CLOSE:
            ch = self.chan.pop(m.a, None)
            if ch and ch["sa"] == 1:
                self.files[ch["name"].decode("latin1")] = bytes(ch["data"])
        elif pc == CHKIN:
            self.cin, self.st = m.x, 0
        elif pc == CHKOUT:
            self.cout, self.st = m.x, 0
        elif pc == CLRCHN:
            self.cin = self.cout = None
        elif pc == CHRIN:
            m.a = self._chrin()
        elif pc == CHROUT:
            if self.cout is not None:
                data = self.chan[self.cout]["data"]
                data.append(m.a)
                if self.fail_after is not None and len(data) >= self.fail_after:
                    self.st = 0x83
        elif pc == READST:
            m.a = self.st
            m.p = (m.p & ~0x82) | (0x02 if m.a == 0 else 0) | (m.a & 0x80)
        elif pc == LOAD:
            ok = self._load()
        m.p = (m.p & ~1) | (0 if ok else 1)
        lo, hi = mem[0x100 + ((m.sp + 1) & 0xFF)], mem[0x100 + ((m.sp + 2) & 0xFF)]
        m.sp = (m.sp + 2) & 0xFF
        m.pc = (((hi << 8) | lo) + 1) & 0xFFFF
        return True

    def _note_status(self):
        self.status_rows.add(screen_text(self.mem[0x400:0x428]).rstrip())

    def keys(self, keys, max_steps=400_000_000):
        """Feed keys; return once the editor asks for one more."""
        self._keys = list(keys)
        m, mem = self.mpu, self.mem
        for n in range(max_steps):
            if not n & 255:
                mem[0xA2] = (mem[0xA2] + 1) & 0xFF  # jiffy clock
                if not n & 0xFFF:
                    self._note_status()
            if m.pc >= 0xE000:
                if not self._kernal(m.pc):
                    self._note_status()
                    return
            else:
                m.step()
        raise AssertionError(f"runaway at ${m.pc:04x}")

    # ---- document access -------------------------------------------------
    def w16(self, addr):
        return self.mem[addr] | (self.mem[addr + 1] << 8)

    def text(self):
        gs, ge = self.w16(SYM["GAP_START"]), self.w16(SYM["GAP_END"])
        return bytes(self.mem[WB:gs]) + bytes(self.mem[ge:WBE])

    def set_text(self, text, basic, name=b"", dirty=True):
        """Put a document in the buffer as if it had been typed."""
        mem = self.mem
        mem[WB : WB + len(text)] = list(text)
        gs = WB + len(text)
        mem[SYM["GAP_START"]], mem[SYM["GAP_START"] + 1] = gs & 0xFF, gs >> 8
        mem[SYM["GAP_END"]], mem[SYM["GAP_END"] + 1] = WBE & 0xFF, WBE >> 8
        mem[SYM["IS_BASIC"]] = 0xFF if basic else 0
        mem[SYM["IS_DIRTY"]] = 0xFF if dirty else 0
        mem[SYM["IS_NEW_FILE"]] = 0 if name else 0xFF
        mem[SYM["FNAME_BUF"] : SYM["FNAME_BUF"] + len(name)] = list(name)
        mem[SYM["FNAME_LEN"]] = len(name)
        self.keys([0x0C])  # CTRL+L: redraw, resync the viewport

    def place(self, text, cur, basic, name=b"DOC", dirty=False):
        """A document with the cursor at offset cur, on screen."""
        self.set_text(text, basic, name, dirty)
        mem = self.mem
        ge = WBE - (len(text) - cur)
        mem[ge:WBE] = list(text[cur:])
        for sym, val in (("GAP_START", WB + cur), ("GAP_END", ge), ("TOP_LINE", WB)):
            mem[SYM[sym]], mem[SYM[sym] + 1] = val & 0xFF, val >> 8
        mem[SYM["LEFT_COL"]] = mem[SYM["CURSOR_ROW"]] = 0
        self.call("ensure_cursor_visible")
        self.keys([KEY_REDRAW])

    def call(self, routine):
        """Run one of the editor's subroutines to its RTS."""
        m, pc = self.mpu, self.mpu.pc
        for b in (0xFF, 0xEF):  # return to $FFF0
            self.mem[0x100 + m.sp] = b
            m.sp = (m.sp - 1) & 0xFF
        m.pc = SYM[routine]
        for _ in range(5_000_000):
            if m.pc == 0xFFF0:
                m.pc = pc
                return
            m.step()
        raise AssertionError(f"{routine} did not return")

    def cycles(self, keys):
        before = self.mpu.processorCycles
        self.keys(keys)
        return self.mpu.processorCycles - before

    def screen(self):
        """The 24 text rows: screen codes and colours."""
        return bytes(self.mem[0x428:0x7E8]), bytes(
            b & 15 for b in self.mem[0xD828:0xDBE8]
        )

    def view(self):
        return tuple(self.flag(n) for n in ("LEFT_COL", "CURSOR_ROW", "CURSOR_COL")) + (
            self.w16(SYM["TOP_LINE"]),
        )

    def gap(self):
        return self.w16(SYM["GAP_START"]), self.w16(SYM["GAP_END"])

    def flag(self, name):
        return self.mem[SYM[name]]

    def fname(self):
        a = SYM["FNAME_BUF"]
        return bytes(self.mem[a : a + self.flag("FNAME_LEN")])

    def saw(self, text):
        return any(row.startswith(text) for row in self.status_rows)


def check(cond, what):
    assert cond, what
    print(f"ok: {what}")


def load_keys(name):
    return [KEY_F3] + list(name) + [KEY_RETURN]


def test_oversized_load():
    big = b"".join(b"; LINE %d OF A LONG SOURCE FILE\r" % i for i in range(1200))
    assert len(big) > WBE - WB
    ed = Editor({"BIG": big})
    ed.set_text(b"", basic=False, dirty=False)
    ed.keys(load_keys(b"BIG"))
    check(ed.saw("FILE TOO LARGE"), "a file bigger than the buffer is reported")
    check(
        ed.fname() == b"" and ed.flag("IS_NEW_FILE") and ed.flag("IS_DIRTY"),
        "and what was read is an unnamed, unsaved document",
    )
    check(
        ed.text() == big[: WBE - WB] and ed.files["BIG"] == big, "nothing else changed"
    )
    # a file that fits exactly is not "too large"
    fits = big[: WBE - WB]
    ed = Editor({"FITS": fits})
    ed.keys(load_keys(b"FITS"))
    check(
        ed.text() == fits and ed.fname() == b"FITS" and not ed.saw("FILE TOO LARGE"),
        "a file that exactly fills the buffer loads normally",
    )


def test_text_or_binary():
    src = b"\r; STARTS WITH AN EMPTY LINE\r*=$C000\r LDA #1\r RTS\r"
    ed = Editor({"SRC": src, "ONE": b"\r", "ML": bytes.fromhex("00c0a90160")})
    ed.keys(load_keys(b"SRC"))
    check(
        ed.text() == src and not ed.loads and ed.fname() == b"SRC",
        "a text file starting with an empty line loads as text",
    )
    ed.keys(load_keys(b"ONE"))
    check(ed.text() == b"\r" and not ed.loads, "so does a one-byte file")
    ed.keys(load_keys(b"ML"))
    check(
        ed.loads == ["MODDIS"] and ed.text().startswith(b".ORG $C000\r    LDA #$01"),
        "a PRG with a load address is still disassembled",
    )
    check(ed.fname() == b"", "and the listing does not keep the binary's name")
    # a load address whose lo byte is printable: the hi byte gives it away
    ed = Editor({"ML2": bytes.fromhex("2008a90160")})
    ed.keys(load_keys(b"ML2"))
    check(
        ed.text().startswith(b".ORG $0820\r"), "a binary at $0820 is not taken for text"
    )


def test_large_basic_save():
    line = b'%d PRINT"HELLO WORLD";A$:GOSUB 1000:IF X=1 THEN GOTO 20\r'
    src = b"".join(line % i for i in range(10, 2900, 10))
    assert 2 * len(src) > WBE - WB  # text + tokens cannot sit side by side
    ed = Editor()
    ed.set_text(src, basic=True, name=b"PROG")
    ed.keys([KEY_F5, KEY_RETURN])
    prg = ed.files.get("PROG", b"")
    check(
        prg[:2] == b"\x01\x08" and prg[-2:] == b"\x00\x00" and len(prg) > 10000,
        "a 16K BASIC listing saves as a tokenized PRG",
    )
    check(
        ed.text() == src and not ed.flag("IS_DIRTY") and ed.loads == ["MODTOK"],
        "the text never left the buffer, and MODDET was not needed to restore it",
    )
    ed.keys([0x0E])  # CTRL+N, nothing to confirm
    ed.keys(load_keys(b"PROG"))
    check(
        ed.text() == src and ed.flag("IS_BASIC"),
        "and it loads back to the same listing",
    )


def test_basic_load_without_moddet():
    prog = bytes.fromhex("0108 0b08 0a00 99224849 2200 0000".replace(" ", ""))
    ed = Editor({"PROG": prog}, modules=("MODTOK",))
    ed.set_text(b"10 REM OLD\r", basic=True, name=b"OLD", dirty=False)
    ed.keys(load_keys(b"PROG"))
    check(ed.saw("MODULE NOT FOUND"), "a BASIC load without MODDET says so")
    check(
        ed.text() == b"" and ed.fname() == b"" and ed.flag("IS_NEW_FILE"),
        "and leaves an empty new document, not token bytes flagged as BASIC",
    )
    check(ed.files["PROG"] == prog, "the file on disk is untouched")


def test_disassemble_asks_first():
    src = b"*=$C000\r LDA #1\r RTS\r"
    pick = [KEY_F8, KEY_DOWN, KEY_RETURN]  # F8 > Disassemble
    ed = Editor()
    ed.set_text(src, basic=False, name=b"SRC")
    ed.keys(pick)
    check(
        ed.saw("SAVE BEFORE DISASM (Y/N)?"),
        "Disassemble asks when there are unsaved changes",
    )
    ed.keys([KEY_STOP])
    check(ed.text() == src and not ed.loads, "STOP cancels: the document is unchanged")
    ed.keys(pick + [ord("N")])
    check(
        ed.loads == ["MODDIS"] and ed.text().startswith(b".ORG $"),
        "N goes ahead and disassembles",
    )
    check(ed.fname() == b"", "and the result does not keep the source's name")
    ed = Editor()
    ed.set_text(src, basic=False, name=b"SRC", dirty=False)
    ed.keys(pick)
    check(
        ed.loads == ["MODDIS"] and not ed.saw("SAVE BEFORE DISASM"),
        "a saved document is disassembled without a prompt",
    )


def cursor(ed):
    """(offset of the cursor in the text, screen row it is drawn on)"""
    return ed.w16(SYM["GAP_START"]) - WB, ed.flag("CURSOR_ROW")


def test_save_keeps_cursor():
    text = b"".join(b"; LINE %d\r LDA #%d\r" % (i, i) for i in range(40))
    ed = Editor()
    ed.set_text(text, basic=False, name=b"SRC")
    ed.keys([KEY_UP] * 7)
    before = cursor(ed)
    assert 0 < before[0] < len(text)
    ed.keys([KEY_F5, KEY_RETURN])
    check(
        ed.files.get("SRC") == text and cursor(ed) == before,
        "saving a text file leaves the cursor where it was",
    )
    ed.keys([ord("X")])
    check(
        ed.text() == text[: before[0]] + b"X" + text[before[0] :],
        "and the next key types there, not at the end of the file",
    )
    ed.keys([0x14, KEY_F5, KEY_STOP])  # DEL the X; F5, then cancel the prompt
    check(
        cursor(ed) == before and ed.text() == text, "a cancelled save doesn't move it"
    )
    prog = b"".join(b'%d PRINT"LINE";I:GOSUB 500\r' % i for i in range(10, 600, 10))
    ed = Editor()
    ed.set_text(prog, basic=True, name=b"PROG")
    ed.keys([KEY_UP] * 30)
    before = cursor(ed)
    ed.keys([KEY_F5, KEY_RETURN])
    check(
        ed.text() == prog and cursor(ed) == before and "PROG" in ed.files,
        "a BASIC save keeps it too",
    )


def test_filename_prompt():
    text = b"; SOURCE\r"
    ed = Editor()
    ed.set_text(text, basic=False)  # unnamed
    ed.keys([KEY_F5, ord("N"), KEY_RETURN, KEY_RETURN])  # "BASIC?" N, then no name
    check(not set(ed.files) - set(MODULES), "RETURN on an empty name saves nothing")
    ed.keys([KEY_F1, 0x1C, ord("A"), 0x90, ord("B"), KEY_RETURN])  # F1 and colour codes
    check(
        ed.files.get("AB") == text and ed.fname() == b"AB",
        "control codes are not accepted into a filename",
    )


def directory(entries, free):
    """A "$" listing as the drive sends it: (name, type, blocks) entries."""
    out = bytearray(b"\x01\x04\x01\x01\x00\x00\x12" + b'"TEST DISK       " 01 2A\x00')
    for name, ftype, blocks in entries:
        pad = b" " * (4 - len(str(blocks)))
        line = pad + b'"' + name + b'"' + b" " * (17 - len(name)) + ftype + b" "
        out += b"\x01\x01" + bytes([blocks & 0xFF, blocks >> 8]) + line + b"\x00"
    out += b"\x01\x01" + bytes([free & 0xFF, free >> 8]) + b"BLOCKS FREE.\x00\x00\x00"
    return bytes(out)


def test_disk_utility():
    pick = [KEY_F8, KEY_DOWN, KEY_DOWN, KEY_DOWN, KEY_RETURN]  # F8 > Disk Utility
    # a SEQ text file that opens with a control code (switch to lower case)
    notes = b"\x0eA SEQ FILE\rWITH TWO LINES\r"
    listing = directory([(b"NOTES", b"SEQ", 1), (b"GAME", b"PRG", 40)], 3160)
    ed = Editor({"$": listing, "NOTES": notes})
    ed.keys(pick)
    row = screen_text(ed.mem[0x428:0x450])
    check(
        "FREE:" in row and row.split("FREE:")[1].split()[0] == "3160",
        "the disk utility shows the free-block count from the listing itself",
    )
    ed.keys([KEY_RETURN])  # open the first entry
    check(
        ed.text() == notes and ed.fname() == b"NOTES" and ed.loads == ["MODDSK"],
        "RETURN on a SEQ entry loads it as text, the way F6 does",
    )
    # more entries than one page holds: the count is still read
    many = [(b"FILE%02d" % i, b"PRG", i) for i in range(40)]
    ed = Editor({"$": directory(many, 123)})
    ed.keys(pick)
    row = screen_text(ed.mem[0x428:0x450])
    check(
        row.split("FREE:")[1].split()[0] == "123",
        "also when the directory runs past one page",
    )


# ---- the screen ------------------------------------------------------------

FG = 0x0E  # DEFAULT_FG_COLOR
BASIC_DOC = b"".join(
    b'%d PRINT"HELLO";A$:GOSUB 1000:X=X+1\r' % (i * 10) for i in range(1, 61)
)
ASM_DOC = b"".join(
    b"LOOP%d:  LDA TABLE,X   ; NEXT BYTE\r        STA $D020\r" % i for i in range(40)
)


def row_of(ed, n):
    chars, colors = ed.screen()
    return screen_text(chars[n * 40 : n * 40 + 40]), list(colors[n * 40 : n * 40 + 40])


def test_syntax_colors():
    ed = Editor()
    ed.place(b'10 PRINT"HI";A:GOTO 10:REM X+1\r20 PRINTER=TO+FORK\r', 0, basic=True)
    text, colors = row_of(ed, 0)
    want = [7] * 2 + [FG] + [3] * 5 + [5] * 4 + [FG] * 3 + [3] * 4 + [FG] * 4 + [3] * 3
    check(
        text.rstrip() == '10 PRINT"HI";A:GOTO 10:REM X+1'
        and colors == want + [11] * 4 + [FG] * 10,
        "BASIC: line number, keywords, string, REM",
    )
    _, colors = row_of(ed, 1)
    # PRINTER and FORK are names; TO and + are a keyword and an operator
    check(
        colors[:20] == [7] * 2 + [FG] * 8 + [3] * 4 + [FG] * 4 + [FG] * 2,
        "BASIC: a keyword inside a longer word is not coloured",
    )
    ed.place(b'LOOP:  LDA #"A" ; C\r.BYTE 1\r* = $C000\r', 0, basic=False)
    _, colors = row_of(ed, 0)
    want = [3] * 5 + [FG] * 2 + [7] * 3 + [FG] * 2 + [5] * 3 + [FG] + [15] * 3
    check(colors[:19] == want, "assembly: label, mnemonic, string, comment")
    check(
        row_of(ed, 1)[1][:7] == [8] * 5 + [FG] * 2 and row_of(ed, 2)[1][0] == 8,
        "assembly: directives",
    )
    # what a word is depends on what follows it, and on where it stands
    LB, MN, DR, CM = 3, 7, 8, 15
    for line, want in (
        (b"    .BYTE 1", [FG] * 4 + [DR] * 5 + [FG] * 2),
        (b"LOOP: .WORD 2 ; X", [LB] * 5 + [FG] + [DR] * 5 + [FG] * 3 + [CM] * 3),
        (b"    *= $C000", [FG] * 4 + [DR] + [FG] * 7),
        (b"BORDER = $D020 ; X", [LB] * 6 + [FG] * 9 + [CM] * 3),
        (b"BORDER=$D020", [LB] * 6 + [FG] * 6),
        (b"LDA #1 ; X", [MN] * 3 + [FG] * 4 + [CM] * 3),
        (b"RTS", [MN] * 3),
        (b"LOOP:LDA #1", [LB] * 5 + [MN] * 3 + [FG] * 3),
        (b"LOOP: RTS", [LB] * 5 + [FG] + [MN] * 3),
        (b"; LOOP: = .BYTE", [CM] * 15),
    ):
        ed.place(line + b"\r", 0, basic=False)
        got = row_of(ed, 0)[1][: len(want)]
        assert got == want, f"{line!r}: {got}"
    print("ok: assembly: directives after blanks, equates, a mnemonic in column 0")
    # a label or an equate whose ':' or '=' is past the window's right edge
    for line, colour in ((b"A" * 60 + b": RTS", LB), (b"A" * 60 + b" = 1", LB)):
        ed.place(line + b"\r", 0, basic=False)
        assert row_of(ed, 0)[1] == [colour] * 40, line
    ed.place(b"A" * 60 + b" #1\r", 0, basic=False)
    check(row_of(ed, 0)[1] == [MN] * 40, "and a word wider than the window")
    # the window scrolled sideways: colours still follow the text
    line = b"10 REM" + b" " * 40 + b'X\r20 A=1:PRINT"' + b"Z" * 50 + b'":GOTO 20\r'
    ed.place(line, len(line) - 1, basic=True)
    left = ed.flag("LEFT_COL")
    text, colors = row_of(ed, 1)
    logical = b'20 A=1:PRINT"' + b"Z" * 50 + b'":GOTO 20'
    want = [7] * 2 + [FG] * 2 + [3] + [FG] * 2 + [3] * 5 + [5] * 52 + [FG] + [3] * 4
    want = (want + [FG] * 3 + [FG] * 40)[left : left + 40]
    check(
        left > 0
        and text.rstrip() == logical.decode()[left : left + 40].rstrip()
        and colors == want,
        "a line scrolled sideways shows the right columns in the right colours",
    )
    check(
        row_of(ed, 0)[1] == ([11] * 40)[: 47 - left] + [FG] * (left - 7), "and its REM"
    )


def edit_session(ed, seed, steps, mix=(0.45, 0.60, 0.66, 0.70)):
    """Random editing; after every key the screen must be what a full
    redraw gives, and the cursor state what a full recompute gives.
    mix = where typing, DEL, RETURN and page keys end on a 0..1 scale;
    cursor keys take the rest."""
    r = random.Random(seed)
    moves = [KEY_LEFT, KEY_RIGHT, KEY_UP, KEY_DOWN]
    for n in range(steps):
        c = r.random()
        if c < mix[0]:
            key = r.choice(b'AX1 "=:;PRINT')
        elif c < mix[1]:
            key = KEY_DEL
        elif c < mix[2]:
            key = KEY_RETURN
        elif c < mix[3]:
            key = r.choice([KEY_F2, KEY_F4])
        else:
            key = r.choice(moves)
        ed.keys([key] * r.choice([1, 1, 1, 3, 9]))
        shown, state = ed.screen(), ed.view()
        left, row, col, top = state
        at = ed.gap()[0] - WB
        before = ed.text()[:at]
        line_col = at - (before.rfind(b"\r") + 1)
        line_row = before.count(b"\r") - ed.text()[: top - WB].count(b"\r")
        where = f"seed {seed} step {n} key ${key:02x}"
        assert col < 40 and left + col == line_col, f"{where}: column {state}"
        assert row < 24 and row == line_row, f"{where}: row {state}"
        ed.keys([KEY_REDRAW])
        assert ed.screen() == shown, f"seed {seed} step {n} key ${key:02x}: screen"
        ed.call("ensure_cursor_visible")
        assert ed.view() == state, f"seed {seed} step {n} key ${key:02x}: cursor"


CR = 0x0D


def model_key(text, pos, goal, key):
    """What one key does to a plain-text document: (text, cursor, goal).
    goal is the column a run of up / down / page keys aims for, or None."""

    def down(p):
        end = text.find(b"\r", p)
        if end < 0:
            return len(text)  # the last line: to its end
        nxt = text.find(b"\r", end + 1)
        return min(end + 1 + goal, len(text) if nxt < 0 else nxt)

    def up(p):
        start = text.rfind(b"\r", 0, p) + 1
        if start == 0:
            return 0  # the first line: to its start
        return min(text.rfind(b"\r", 0, start - 1) + 1 + goal, start - 1)

    if key in (KEY_UP, KEY_DOWN, KEY_F2, KEY_F4):
        if goal is None:
            goal = pos - (text.rfind(b"\r", 0, pos) + 1)
        for _ in range(24 if key in (KEY_F2, KEY_F4) else 1):
            pos = down(pos) if key in (KEY_DOWN, KEY_F4) else up(pos)
        return text, pos, goal
    if key == KEY_LEFT:
        pos = max(pos - 1, 0)
    elif key == KEY_RIGHT:
        pos = min(pos + 1, len(text))
    elif key == KEY_DEL:
        if pos:
            text, pos = text[: pos - 1] + text[pos:], pos - 1
    else:
        text, pos = text[:pos] + bytes([key]) + text[pos:], pos + 1
    return text, pos, None


def model_session(ed, text, pos, seed, steps, weights):
    """Random keys on a plain-text document, against model_key: after
    every key the text and the cursor must be the model's, the cursor's
    row and column what a full recompute gives, and the screen what a
    full redraw gives. weights = (typing, DEL, RETURN, page, cursor)."""
    r = random.Random(seed)
    ed.place(text, pos, basic=False)
    goal = None
    kinds = ["type", "del", "return", "page", "move"]
    for n in range(steps):
        kind = r.choices(kinds, weights)[0]
        if kind == "type":
            key = r.choice(b"AX1 .;:=")
        elif kind == "del":
            key = KEY_DEL
        elif kind == "return":
            key = KEY_RETURN
        elif kind == "page":
            key = r.choice([KEY_F2, KEY_F4])
        else:
            key = r.choice([KEY_LEFT, KEY_RIGHT, KEY_UP, KEY_DOWN, KEY_UP, KEY_DOWN])
        count = r.choice([1, 1, 1, 2, 5])
        where = f"seed {seed} step {n} key ${key:02x} x{count}"
        ed.keys([key] * count)
        for _ in range(count):
            text, pos, goal = model_key(text, pos, goal, key)
        assert ed.text() == text, f"{where}: the text"
        assert (
            ed.gap()[0] - WB == pos
        ), f"{where}: cursor at {ed.gap()[0] - WB}, not {pos}"
        shown, state = ed.screen(), ed.view()
        left, row, col, top = state
        line_col = pos - (text.rfind(b"\r", 0, pos) + 1)
        line_row = text[:pos].count(b"\r") - text[: top - WB].count(b"\r")
        assert col < 40 and left + col == line_col, f"{where}: column {state}"
        assert 0 <= line_row < 24 and row == line_row, f"{where}: row {state}"
        saved_goal = (ed.flag("GOAL_SET"), ed.flag("GOAL_COL"))
        ed.keys([KEY_REDRAW])
        assert ed.screen() == shown, f"{where}: screen"
        ed.call("ensure_cursor_visible")
        assert ed.view() == state, f"{where}: cursor state"
        # CTRL+L is a key like any other to the editor; to the session it is not
        ed.mem[SYM["GOAL_SET"]], ed.mem[SYM["GOAL_COL"]] = saved_goal


def test_editing_against_a_model():
    r = random.Random(7)

    def doc(lines, longest):
        out = []
        for i in range(lines):
            n = r.choice([0, 0, 3, 12, 30, longest])
            out.append(b"".join(bytes([r.choice(b"ABC ;.=")]) for _ in range(n)))
        return b"\r".join(out)

    # (lines, longest line, sessions, steps, weights: type DEL RETURN page cursor)
    plans = (
        (90, 38, 4, 70, (30, 15, 15, 10, 30)),  # everything, short lines
        (90, 38, 3, 70, (5, 30, 30, 5, 30)),  # mostly RETURN and DEL
        (120, 38, 3, 60, (5, 5, 5, 45, 40)),  # mostly paging and cursor keys
        (60, 70, 3, 60, (25, 20, 20, 10, 25)),  # lines wider than the window
        (8, 30, 2, 60, (10, 30, 30, 15, 15)),  # a text shorter than the window
    )
    seed = 100
    for lines, longest, sessions, steps, weights in plans:
        for _ in range(sessions):
            text = doc(lines, longest)
            ed = Editor()
            model_session(ed, text, r.randrange(len(text) + 1), seed, steps, weights)
            seed += 1
    print(f"ok: {seed - 100} random editing sessions match a model of the document")


def test_partial_repaints():
    # Typing, DEL and cursor moves inside a line repaint one row, or none,
    # and work out only the cursor's column. Whatever they leave on screen
    # has to be exactly what redrawing everything would.
    ed = Editor()
    ed.place(BASIC_DOC, BASIC_DOC.index(b"\r", len(BASIC_DOC) // 2), basic=True)
    edit_session(ed, 1, 60)
    ed.place(ASM_DOC, 5, basic=False)
    edit_session(ed, 2, 60)
    ed.place(b"", 0, basic=True)
    edit_session(ed, 3, 40)
    print("ok: one-row and cursor-only repaints match a full redraw (3 sessions)")
    # RETURN (with BASIC's line numbering), DEL at the start of a line and
    # the page keys: rows moved up or down and two rows drawn
    ed.place(BASIC_DOC, BASIC_DOC.index(b"\r", len(BASIC_DOC) // 3), basic=True)
    edit_session(ed, 4, 80, mix=(0.10, 0.40, 0.70, 0.80))
    ed.place(ASM_DOC, len(ASM_DOC) // 2, basic=False)
    edit_session(ed, 5, 80, mix=(0.10, 0.40, 0.70, 0.80))
    print("ok: so do RETURN, a DEL that joins two lines, and paging (2 sessions)")
    # Cursor down past the bottom row and back up past the top one: the
    # rows on screen are moved and one new row drawn, a line at a time.
    ed.place(ASM_DOC, 0, basic=False)
    first = ed.screen()
    for key in (KEY_DOWN, KEY_UP):
        for _ in range(45):
            ed.keys([key])
            shown = ed.screen()
            ed.keys([KEY_REDRAW])
            assert ed.screen() == shown, "scrolled screen differs from a redraw"
    check(
        ed.screen() == first and ed.view() == (0, 0, 0, WB),
        "scrolling a line at a time, down 45 lines and back, redraws nothing wrongly",
    )


def test_sideways_scroll():
    ed = Editor()
    ed.place(b"; " + b"A" * 36 + b"\r; SHORT\r", 38, basic=False)
    lefts = []
    for _ in range(20):
        ed.keys([ord("B")])
        lefts.append(ed.flag("LEFT_COL"))
    check(
        lefts == [0] + [8] * 8 + [16] * 8 + [24] * 3,
        "typing past the right edge scrolls 8 columns at a time",
    )
    ed.keys([KEY_DEL] * 10)
    check(ed.flag("LEFT_COL") == 24, "deleting back inside the window does not scroll")
    ed.keys([KEY_LEFT] * 30)  # column 48 -> 18
    check(ed.flag("LEFT_COL") == 0, "moving left to where column 0 can show goes there")
    ed.keys([KEY_RIGHT] * 30 + [KEY_DOWN])
    check(
        ed.flag("LEFT_COL") == 0 and ed.flag("CURSOR_COL") == 7,
        "and a short line is shown from its start",
    )


def test_settings_popover():
    ed = Editor()
    ed.place(BASIC_DOC, 0, basic=True)
    before = ed.screen()
    ed.keys([KEY_F1, KEY_DOWN, KEY_DOWN, KEY_UP])
    below = slice(14 * 40, 24 * 40)  # rows under the popover
    check(
        ed.screen()[1][below] == before[1][below],
        "moving through the settings leaves the text's colours alone",
    )
    ed.keys([KEY_DOWN, KEY_RIGHT])  # row 2: background
    check(
        ed.mem[0xD021] & 15 == 1 and ed.screen()[1][below] == before[1][below],
        "a new background colour shows at once, still without a repaint",
    )
    ed.keys([KEY_LEFT, KEY_STOP])
    check(ed.screen() == before, "and closing the popover puts the screen back")


def test_settings_values():
    names = ("SETTING_DRIVE", "SETTING_BORDER", "SETTING_BG", "SETTING_FG")
    names += ("SETTING_BLINK", "PROG_DRIVE")
    ed = Editor()
    start = [ed.flag(n) for n in names]
    assert start == [8, 6, 0, 14, 1, 8], start
    # one step right on every row, top to bottom
    ed.keys([KEY_F1] + [KEY_RIGHT, KEY_DOWN] * 5)
    check(
        [ed.flag(n) for n in names] == [9, 7, 1, 15, 0, 8],
        "each row of the settings changes its own setting, and only that",
    )
    # the cursor is back on the drive row: wrap below the minimum and back
    ed.keys([KEY_LEFT, KEY_LEFT])
    drive_low = ed.flag("SETTING_DRIVE")
    ed.keys([KEY_RIGHT, KEY_UP, KEY_RIGHT, KEY_UP, KEY_RIGHT])
    check(
        drive_low == 11
        and [ed.flag(n) for n in names] == [8, 7, 1, 0, 1, 8]
        and ed.mem[0xD020] & 15 == 7,
        "values wrap at both ends, and the drive the IDE loaded from stays put",
    )
    ed.keys([KEY_STOP])


def test_module_picker_box():
    ed = Editor()
    ed.keys([KEY_F8])
    rows = [screen_text(ed.mem[0x400 + 40 * r : 0x428 + 40 * r]) for r in range(3, 12)]
    colors = [ed.mem[0xD800 + 40 * r + 20] & 15 for r in range(3, 12)]
    check(
        rows[1][1:].startswith("]MODULES   F8=CLOSE")
        and [r[2:5] for r in rows[3:8]] == ["1. ", "2. ", "3. ", "4. ", "5. "]
        and rows[0][1] == "p"
        and rows[8][1] == "m"
        and colors == [11, 1, 11, 1, 11, 11, 11, 11, 11],
        "the module picker draws its box, title and five items where they belong",
    )
    ed.keys([KEY_STOP])


def test_line_numbers_in_decimal():
    for text, want in (
        (b"10 PRINT", b"10 PRINT\r20 A"),
        (b"9990 PRINT", b"9990 PRINT\r10000 A"),
        (b"63980 PRINT", b"63980 PRINT\r63990 A"),
    ):
        ed = Editor()
        ed.place(text, len(text), basic=True)
        ed.keys([KEY_RETURN, ord("A")])
        assert ed.text() == want, ed.text()
    ed = Editor()
    ed.place(b"100 A\r105 B", 5, basic=True)
    ed.keys([KEY_RETURN, ord("A")])
    check(
        ed.text() == b"100 A\r102 A\r105 B",
        "RETURN numbers the next BASIC line, with 1 to 5 digits",
    )
    for line in (3, 100, 10007):
        ed = Editor(modules=MODULES + ("MODASM",))
        src = b"*=$C000\r" + b"\r" * (line - 2) + b" BOGUS\r RTS\r"
        ed.set_text(src, basic=False, name=b"SRC", dirty=False)
        ed.keys([KEY_F8, KEY_RETURN] + list(b"OUT") + [KEY_RETURN])
        assert ed.saw(f"ERR {line}: BAD MNEMONIC"), sorted(ed.status_rows)
        assert "OUT" not in ed.files and ed.text() == src
    print("ok: an assembly error names its line, with 1 to 5 digits")


def test_assembler_reports():
    asm = [KEY_F8, KEY_RETURN] + list(b"OUT") + [KEY_RETURN]
    src = b"BORDER = $D020\r*=$C000\r LDA #1\r STA BORDER\r RTS\r"
    ed = Editor(modules=MODULES + ("MODASM",))
    ed.set_text(src, basic=False, name=b"SRC", dirty=False)
    ed.keys(asm)
    check(
        ed.saw("ASSEMBLED $C000-$C005")
        and ed.files.get("OUT") == bytes.fromhex("00c0 a901 8d20d0 60")
        and screen_text(ed.mem[0x400:0x428]).startswith("F3=LOAD"),
        "a good assembly says ASSEMBLED and where the program lies",
    )
    ed.set_text(b"; NOTHING\rX = 1\r", basic=False, name=b"SRC", dirty=False)
    ed.keys(asm)
    assert "ASSEMBLED" in ed.status_rows, sorted(ed.status_rows)
    # RUN/STOP held down as the assembly starts
    ed = Editor({"OUT": b"OLD"}, modules=MODULES + ("MODASM",))
    ed.set_text(src, basic=False, name=b"SRC", dirty=False)
    ed.mem[0xDC01] = 0x7F
    ed.keys(asm)
    check(
        ed.saw("ERR 1: STOPPED") and ed.files["OUT"] == b"OLD" and ed.text() == src,
        "RUN/STOP stops an assembly and leaves the old output file alone",
    )


def test_drive_error_text():
    ed = Editor()
    ed.set_text(b"KEEP ME\r", basic=False, name=b"DOC", dirty=False)
    ed.keys(load_keys(b"NOSUCH"))
    check(
        ed.saw("62,FILE NOT FOUND,00,00") and not ed.saw("I/O ERROR"),
        "a failed load shows what the drive said",
    )
    check(
        ed.text() == b"KEEP ME\r"
        and ed.fname() == b"DOC"
        and screen_text(ed.mem[0x400:0x428]).startswith("F3=LOAD"),
        "the document and the status row are as they were",
    )
    # the drive refuses the file only when it is closed
    ed = Editor()
    ed.set_text(b"TEXT\r", basic=False, name=b"DOC")
    ed.keys([KEY_F5])
    ed.drive_status = b"26,WRITE PROTECT ON,18,00\r"
    ed.keys([KEY_RETURN])
    check(
        ed.saw("26,WRITE PROTECT ON,18,00") and ed.flag("IS_DIRTY"),
        "a save the drive refused shows why, and the document stays unsaved",
    )
    # a drive with nothing to report: the plain message
    ed = Editor()
    ed.set_text(b"TEXT\r", basic=False, name=b"DOC")
    ed.fail_after = 2
    ed.keys([KEY_F5, KEY_RETURN])
    check(ed.saw("I/O ERROR"), "a write error the drive does not explain is I/O ERROR")


def test_loading_indicator():
    prog = bytes.fromhex("0108 0b08 0a00 99224849 2200 0000".replace(" ", ""))
    ed = Editor({"PROG": prog})
    ed.keys(load_keys(b"PROG"))
    check(
        ed.saw("LOADING MODDET") and ed.text() == b'10 PRINT"HI"\r',
        "the status row names the module while it loads",
    )
    check(
        screen_text(ed.mem[0x400:0x428]).startswith("F3=LOAD"),
        "and is back to normal afterwards",
    )


def test_buffer_full():
    ed = Editor()
    full = b"A" * (WBE - WB - 1)
    ed.place(full, len(full), basic=False)
    ed.keys([ord("B")])
    assert ed.text() == full + b"B" and not ed.saw("BUFFER FULL")
    ed.keys([ord("C"), ord("D")])
    check(
        ed.saw("BUFFER FULL") and ed.text() == full + b"B",
        "typing into a full buffer says BUFFER FULL and changes nothing",
    )
    check(
        screen_text(ed.mem[0x400:0x428]).startswith("F3=LOAD"),
        "and the status row comes back",
    )
    ed.keys([KEY_DEL, ord("E")])
    check(ed.text() == full + b"E", "after a DEL there is room again")


def test_sticky_column():
    text = b"A LONG FIRST LINE\rAB\r\rTHE FOURTH LINE IS LONG TOO\r"
    ed = Editor()
    ed.place(text, 10, basic=False)

    def col():
        gs = ed.w16(SYM["GAP_START"]) - WB
        return gs - (text.rfind(b"\r", 0, gs) + 1)

    cols = []
    for key in (KEY_DOWN, KEY_DOWN, KEY_DOWN, KEY_UP, KEY_UP, KEY_UP):
        ed.keys([key])
        cols.append(col())
    check(
        cols == [2, 0, 10, 0, 2, 10],
        "cursor up and down come back to the column they started in",
    )
    ed.keys([KEY_DOWN, KEY_LEFT, KEY_DOWN, KEY_DOWN])
    check(col() == 1, "any other key makes the cursor's own column the new goal")
    ed.place(text, 10, basic=False)
    ed.keys([KEY_F4])  # page down, through the short lines, to the last line
    ed.keys([KEY_UP])
    check(col() == 10, "page down keeps the column too")


def test_basic_from_other_machines():
    # 10 PRINT"HI" as a C128 saves it ($1C01), a VIC-20 ($1001), a PET ($0401)
    for start in (0x1C01, 0x1001, 0x0401):
        link = start + 10
        prog = bytes([start & 0xFF, start >> 8, link & 0xFF, link >> 8])
        prog += bytes.fromhex("0a00 99224849 2200 0000".replace(" ", ""))
        ed = Editor({"PROG": prog})
        ed.keys(load_keys(b"PROG"))
        assert ed.text() == b'10 PRINT"HI"\r' and ed.flag("IS_BASIC"), hex(start)
        assert ed.loads == ["MODDET"] and ed.files["PROG"] == prog
    print("ok: a BASIC program saved at $1C01, $1001 or $0401 loads as a listing")
    # machine code at an address ending in $01 is still machine code
    for ml in ("01c0 a901 8d20d0 60", "0110 0b10 a9", "0120 0920 a9018d20d0 60 00"):
        ed = Editor({"ML": bytes.fromhex(ml.replace(" ", ""))})
        ed.keys(load_keys(b"ML"))
        assert ed.loads == ["MODDIS"] and not ed.flag("IS_BASIC"), ml
    print("ok: machine code at an address ending in $01 is still disassembled")


def test_buffer_size():
    check(
        WBE == 0x9FFF and WBE - WB >= 27 * 1024,
        f"the buffer runs to $9FFF: {WBE - WB} bytes",
    )


def test_speed():
    # Cycle budgets (1 MHz: 1000 cycles = 1 ms), roughly twice what each
    # costs now and a fraction of what it used to (typing 45K, DEL 360K,
    # cursor left 29K, cursor up 39K, scrolling a line 420K, a key past
    # column 39 330K, a full redraw 340K).
    ed = Editor()
    ed.place(BASIC_DOC, BASIC_DOC.index(b"\r", len(BASIC_DOC) // 2), basic=True)
    costs = {
        "type a character": (ed.cycles([ord("A")]), 18_000),
        "DEL": (ed.cycles([KEY_DEL]), 18_000),
        "cursor left": (ed.cycles([KEY_LEFT]), 5_000),
        "cursor up": (ed.cycles([KEY_UP]), 25_000),
        "full redraw": (ed.cycles([KEY_REDRAW]), 180_000),
    }
    ed.keys([KEY_DOWN] * 30)  # the cursor is on the bottom row now
    costs["scrolling one line"] = (ed.cycles([KEY_DOWN]), 60_000)
    ed.keys([KEY_RIGHT] + [ord("B")] * 12)
    costs["a key past column 39"] = (ed.cycles([ord("C")] * 16) // 16, 45_000)
    # RETURN and a DEL that joins two lines move the rows below and draw
    # two (they cost a full redraw and more: 115K-195K and 120K-145K); a
    # page key finds its place and moves the gap in one block (240K-360K).
    ends = [i for i, c in enumerate(BASIC_DOC) if c == 0x0D]
    for row in (0, 12, 23):
        for what, keys, budget in (
            ("RETURN", [KEY_RETURN], 75_000),
            ("DEL joining two lines", [KEY_DEL], 90_000),
            ("page down", [KEY_F4], 230_000),
            ("page up", [KEY_F2], 230_000),
        ):
            ed.place(BASIC_DOC, ends[43], basic=True)  # row 23, 20 lines down
            ed.keys([KEY_UP] * (23 - row))
            assert ed.flag("CURSOR_ROW") == row
            if keys == [KEY_DEL]:
                ed.keys([KEY_RIGHT])  # to the start of the next line
            costs[f"{what}, row {row}"] = (ed.cycles(keys), budget)
    for what, (cost, budget) in costs.items():
        assert cost < budget, f"{what}: {cost} cycles, budget {budget}"
    print(
        "ok: typing, DEL, RETURN, cursor, paging, scrolling and redraw are inside"
        " their cycle budgets"
    )


# ---- saving only reads the buffer --------------------------------------------


def test_save_reads_only():
    text = b"; ONE\r LDA #1\r; LAST LINE, NO CR"
    ed = Editor()
    ed.place(text, 9, basic=False, name=b"SRC", dirty=True)
    gap = ed.gap()
    ed.keys([KEY_F5, KEY_RETURN])
    check(
        ed.files.get("SRC") == text + b"\r",
        "a text file is written from both sides of the gap, with a final CR",
    )
    check(
        ed.text() == text and ed.gap() == gap and not ed.flag("IS_DIRTY"),
        "and the document is exactly as it was",
    )
    prog = b'10 PRINT"A";:GOTO 30\r20 REM\r30 ?"LAST LINE, NO CR"'
    for cur in (0, 15, len(prog)):
        ed = Editor()
        ed.place(prog, cur, basic=True, name=b"PROG", dirty=True)
        gap = ed.gap()
        ed.keys([KEY_F5, KEY_RETURN])
        prg = ed.files.get("PROG", b"")
        assert prg[:2] == b"\x01\x08" and prg.endswith(b'\x99"LAST LINE, NO CR"\0\0\0')
        assert ed.text() == prog and ed.gap() == gap and ed.loads == ["MODTOK"]
    print("ok: a BASIC save leaves text and cursor alone, wherever the cursor is")
    # the buffer nearly full, the last line without a CR
    line = b'%d PRINT"HELLO WORLD";A$:GOSUB 1000:IF X=1 THEN GOTO 20\r'
    # Whole lines, then a last line of colons that ends in a keyword. Cutting
    # the listing at a fixed offset would put the keyword inside a string
    # for some buffer sizes, and the buffer's size follows the editor's.
    body = b"".join(line % i for i in range(10, 9000, 10))
    room = WBE - WB
    assert len(body) > room, "the buffer has outgrown this listing"
    keep = body[: body.rindex(b"\r", 0, room - 12) + 1]
    full = keep + b"9999 " + b":" * (room - len(keep) - 11) + b":PRINT"
    assert len(full) == room and full[-7] != 0x0D
    prog = full[40:]
    ed = Editor()
    ed.place(prog, 100, basic=True, name=b"BIG", dirty=True)
    ed.keys([KEY_F5, KEY_RETURN])
    prg = ed.files.get("BIG", b"")
    check(
        prg.endswith(b":\x99\0\0\0") and ed.text() == prog and not ed.flag("IS_DIRTY"),
        "also with 40 bytes free in the buffer",
    )
    # Full to the last byte, a listing cannot be loaded again (MODDET needs
    # two bytes to turn round in): refused, with nothing written.
    ed = Editor()
    ed.place(full, 100, basic=True, name=b"FULL", dirty=True)
    ed.keys([KEY_F5, KEY_RETURN])
    check(
        ed.saw("FILE TOO LARGE") and "FULL" not in ed.files and ed.text() == full,
        "a buffer full to its last byte is refused before the file is opened",
    )


def test_basic_save_failures():
    prog = b"".join(b'%d PRINT"LINE";I:GOSUB 500\r' % i for i in range(10, 600, 10))
    old = b"\x01\x08OLD VERSION"

    def editor(**kw):
        ed = Editor({"PROG": old}, **kw)
        ed.place(prog, 200, basic=True, name=b"PROG", dirty=True)
        return ed, ed.gap()

    def untouched(ed, gap):
        return ed.text() == prog and ed.gap() == gap and ed.flag("IS_DIRTY")

    ed, gap = editor(modules=("MODDET",))
    ed.keys([KEY_F5, KEY_RETURN])
    check(
        ed.saw("MODULE NOT FOUND") and ed.files["PROG"] == old and untouched(ed, gap),
        "without MODTOK nothing is written and the old file stays",
    )
    ed, gap = editor()
    ed.fail_after = 300
    ed.keys([KEY_F5, KEY_RETURN])
    check(
        ed.saw("I/O ERROR") and untouched(ed, gap),
        "a write error is reported and the text is still there, unsaved",
    )
    # '?' comes back as PRINT: a listing that would outgrow the buffer on
    # load is refused before the file is opened
    big = b"".join(b"%d ?A:?B:?C:?D\r" % i for i in range(1, 2000))[: WBE - WB - 50]
    big = big[: big.rfind(b"\r") + 1]
    ed = Editor({"PROG": old})
    ed.place(big, 50, basic=True, name=b"PROG", dirty=True)
    ed.keys([KEY_F5, KEY_RETURN])
    check(
        ed.saw("FILE TOO LARGE") and ed.files["PROG"] == old and ed.text() == big,
        "a program that could not be loaded again is refused, the old file kept",
    )


def main():
    for name in ("editor",) + tuple(m.lower() for m in MODULES):
        if not (BUILD / f"{name}.prg").exists():
            sys.exit(f"build/{name}.prg not found — run: bash make_petproject.sh")
    test_oversized_load()
    test_text_or_binary()
    test_large_basic_save()
    test_basic_load_without_moddet()
    test_disassemble_asks_first()
    test_save_keeps_cursor()
    test_filename_prompt()
    test_disk_utility()
    test_syntax_colors()
    test_partial_repaints()
    test_editing_against_a_model()
    test_sideways_scroll()
    test_settings_popover()
    test_settings_values()
    test_module_picker_box()
    test_line_numbers_in_decimal()
    test_assembler_reports()
    test_drive_error_text()
    test_loading_indicator()
    test_buffer_full()
    test_sticky_column()
    test_basic_from_other_machines()
    test_buffer_size()
    test_speed()
    test_save_reads_only()
    test_basic_save_failures()
    print("\nall editor tests passed")


if __name__ == "__main__":
    main()
