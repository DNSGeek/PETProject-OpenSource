#!/usr/bin/env python3
"""End-to-end tests for MODASM: the .include directive, plus parser and
output regressions (labels, @locals, expressions, .org gaps, the manual's
complete example).

Runs the real assembled module (build/modasm.prg) on an emulated 6502
(py65), with the Kernal channel-I/O entry points stubbed by a fake IEC
drive that mimics the 1541 behaviors the assembler depends on:

  * the final byte of a file arrives TOGETHER with the EOF status (EOI);
  * reading a drained channel again raises a read-timeout status;
  * any OPEN/CLOSE/CHKIN bus command drops an active LISTEN, so issuing
    one while the output file's channel is selected is a bug (the fake
    drive asserts on it instead of corrupting output like real hardware).

Usage:
    bash build_modules.sh        # produces build/modasm.prg
    python3 tests/test_include.py

Requires: pip install py65
"""

import sys
from pathlib import Path

from py65.devices.mpu6502 import MPU

REPO = Path(__file__).resolve().parent.parent
PRG = REPO / "build" / "modasm.prg"

# ---- Kernal entry points (must match modasm.asm) ----
SETLFS, SETNAM, OPEN, CLOSE = 0xFFBA, 0xFFBD, 0xFFC0, 0xFFC3
CHKIN, CHKOUT, CLRCHN = 0xFFC6, 0xFFC9, 0xFFCC
CHRIN, CHROUT, READST, GETIN = 0xFFCF, 0xFFD2, 0xFFB7, 0xFFE4

# ---- modasm.asm interface addresses ----
MOD_COMMAND = 0x0213
MOD_BUF = 0x0214  # lo/hi
MOD_GAP_START = 0x0216
MOD_GAP_END = 0x0218
MOD_BUF_END = 0x021A
MOD_DRIVE = 0x021C
MOD_STATUS = 0x021E
BATCH_FNAME_LEN = 0x02C0
BATCH_FNAME = 0x02C1
ASM_ERR_LINE_LO = 0xC008
ASM_ERR_MSG = 0xC00A
SRC_DEPTH = 0xBF00
CIA1_PRB = 0xDC01  # keyboard matrix columns; bit 7 low on row 7 = RUN/STOP

BUF_START = 0x3000
RETURN_TO = 0xCFFF  # sentinel return address for the module's RTS


def sc_decode(codes):
    """Decode a zero-terminated screen-code string (error messages)."""
    out = []
    for c in codes:
        if c == 0:
            break
        if 1 <= c <= 26:
            out.append(chr(ord("A") + c - 1))
        elif c == 0x20:
            out.append(" ")
        elif c == 0x2F:
            out.append("/")
        else:
            out.append("?")
    return "".join(out)


class FakeDrive:
    """Minimal IEC drive + Kernal channel-table emulation."""

    def __init__(self, files):
        self.files = dict(files)  # name -> bytes (disk contents)
        self.open_files = {}  # lfn -> dict
        self.st = 0  # Kernal status byte ($90)
        self.dflt_in = None  # CHKIN-selected LFN
        self.dflt_out = None  # CHKOUT-selected LFN
        self.screen = bytearray()  # CHROUT with no output channel
        self.pend_lfn = self.pend_dev = self.pend_sa = 0
        self.pend_name = ""
        self.bus_violations = []
        self.status = b"00, OK,00,00\r"  # error channel (SA 15) text
        self.full = False  # True: writes end in 72, DISK FULL

    def _bus_command(self, what):
        # OPEN/CLOSE/CHKIN all put commands on the serial bus under ATN,
        # ending in UNLISTEN — which silently drops an active LISTEN.
        # Real hardware would then lose subsequent CHROUT bytes; we
        # record it as a violation so tests fail loudly.
        if self.dflt_out is not None:
            self.bus_violations.append(
                f"{what} issued while output channel {self.dflt_out} active"
            )

    # ---- Kernal API ----
    def setlfs(self, a, x, y):
        self.pend_lfn, self.pend_dev, self.pend_sa = a, x, y

    def setnam(self, length, addr, mem):
        self.pend_name = bytes(mem[addr : addr + length]).decode("latin1")

    def open(self):
        self._bus_command("OPEN")
        self.st = 0
        if self.pend_lfn in self.open_files:
            return 2  # FILE OPEN error, C=1
        entry = {
            "name": self.pend_name,
            "sa": self.pend_sa,
            "pos": 0,
            "missing": False,
            "data": None,
        }
        if self.pend_sa == 15:  # error channel: reads the current status
            entry["data"] = self.status
        elif self.pend_sa == 1:  # write channel
            name = self.pend_name
            replace = name.startswith("@")
            if replace:
                name = name.split(":", 1)[1]
            entry["name"] = name
            entry["data"] = bytearray()
            # like DOS: an existing name without "@0:" fails (63 FILE
            # EXISTS) and only the error channel says so
            entry["failed"] = name in self.files and not replace
        else:  # read channel: serial OPEN succeeds even if file is absent
            if self.pend_name in self.files:
                entry["data"] = self.files[self.pend_name]
            else:
                entry["missing"] = True
        self.open_files[self.pend_lfn] = entry
        return None  # success, C=0

    def close(self, lfn):
        self._bus_command("CLOSE")
        f = self.open_files.pop(lfn, None)
        if f is not None and f["sa"] == 1:
            if f["failed"]:
                self.status = b"63,FILE EXISTS,00,00\r"
            elif self.full:
                self.status = b"72,DISK FULL,00,00\r"
            else:
                self.files[f["name"]] = bytes(f["data"])
                self.status = b"00, OK,00,00\r"
        if self.dflt_in == lfn:
            self.dflt_in = None
        if self.dflt_out == lfn:
            self.dflt_out = None

    def chkin(self, lfn):
        self._bus_command("CHKIN")
        if lfn not in self.open_files:
            return 3  # FILE NOT OPEN, C=1
        self.dflt_in = lfn
        self.st = 0
        return None

    def chkout(self, lfn):
        if lfn not in self.open_files:
            return 3
        self.dflt_out = lfn
        self.st = 0
        return None

    def clrchn(self):
        self.dflt_in = None
        self.dflt_out = None

    def chrin(self):
        if self.dflt_in is None:
            raise AssertionError("CHRIN with no input channel selected")
        f = self.open_files[self.dflt_in]
        if f["missing"]:
            self.st |= 0x02  # read timeout: drive has nothing to say
            return 0x0D
        data, pos = f["data"], f["pos"]
        if pos < len(data):
            f["pos"] += 1
            # EOI: EOF status arrives WITH the final byte
            self.st = 0x40 if f["pos"] == len(data) else 0
            return data[pos]
        if len(data) == 0:
            # empty file: drive pads with a single CR + EOI
            self.st = 0x40
            return 0x0D
        # reading past EOI-terminated data: timeout on real hardware
        self.st |= 0x42
        return 0x0D

    def chrout(self, byte):
        if self.dflt_out is None:
            self.screen.append(byte)
            return
        f = self.open_files[self.dflt_out]
        if f["sa"] != 1:
            raise AssertionError("CHROUT to a read channel")
        f["data"].append(byte)


class Machine:

    def _w16(self, addr, val):
        self.mem[addr] = val & 0xFF
        self.mem[addr + 1] = (val >> 8) & 0xFF

    def __init__(self, source, files):
        self.mpu = MPU()
        self.mem = self.mpu.memory
        self.drive = FakeDrive(files)

        prg = PRG.read_bytes()
        load = prg[0] | (prg[1] << 8)
        assert load == 0xA000, f"unexpected load address ${load:04x}"
        self.mem[load : load + len(prg) - 2] = list(prg[2:])

        src = source.replace("\n", "\r").encode("latin1")
        end = BUF_START + len(src)
        self.mem[BUF_START:end] = list(src)
        self._w16(MOD_BUF, BUF_START)
        self._w16(MOD_GAP_START, end)  # zero-width gap at buffer end
        self._w16(MOD_GAP_END, end)
        self._w16(MOD_BUF_END, end)
        self.mem[MOD_DRIVE] = 8
        self.mem[MOD_STATUS] = 0xFF
        self.mem[MOD_COMMAND] = 0x01  # batch: no keyboard prompt
        self.mem[CIA1_PRB] = 0xFF  # no key down
        self.stop_on_open = False  # True: RUN/STOP goes down as the output opens
        name = b"OUT"
        self.mem[BATCH_FNAME_LEN] = len(name)
        self.mem[BATCH_FNAME : BATCH_FNAME + len(name)] = list(name)

    def _stub_rts(self):
        m = self.mpu
        lo = self.mem[0x100 + ((m.sp + 1) & 0xFF)]
        hi = self.mem[0x100 + ((m.sp + 2) & 0xFF)]
        m.sp = (m.sp + 2) & 0xFF
        m.pc = (((hi << 8) | lo) + 1) & 0xFFFF

    def _set_carry(self, err):
        if err is None:
            self.mpu.p &= ~self.mpu.CARRY
        else:
            self.mpu.p |= self.mpu.CARRY
            self.mpu.a = err

    def run(self, max_steps=20_000_000):
        m, d = self.mpu, self.drive
        # fake JSR $A000 from RETURN_TO-1
        ret = RETURN_TO - 1
        m.sp = 0xFD
        self.mem[0x1FE] = ret & 0xFF
        self.mem[0x1FF] = ret >> 8
        m.pc = 0xA000
        for _ in range(max_steps):
            pc = m.pc
            if pc == RETURN_TO:
                return
            if pc == SETLFS:
                d.setlfs(m.a, m.x, m.y)
            elif pc == SETNAM:
                d.setnam(m.a, m.x | (m.y << 8), self.mem)
            elif pc == OPEN:
                if self.stop_on_open and d.pend_sa == 1:
                    self.mem[CIA1_PRB] = 0x7F
                self._set_carry(d.open())
            elif pc == CLOSE:
                d.close(m.a)
                self._set_carry(None)
            elif pc == CHKIN:
                self._set_carry(d.chkin(m.x))
            elif pc == CHKOUT:
                self._set_carry(d.chkout(m.x))
            elif pc == CLRCHN:
                d.clrchn()
            elif pc == CHRIN:
                m.a = d.chrin()
            elif pc == CHROUT:
                d.chrout(m.a)
            elif pc == READST:
                m.a = d.st
            elif pc == GETIN:
                raise AssertionError("GETIN called in batch mode")
            else:
                m.step()
                continue
            self._stub_rts()  # every Kernal stub returns like an RTS
        raise AssertionError("execution did not finish (runaway loop?)")

    # ---- result accessors ----
    @property
    def status(self):
        return self.mem[MOD_STATUS]

    @property
    def output(self):
        return self.drive.files.get("OUT")

    @property
    def err_msg(self):
        return sc_decode(self.mem[ASM_ERR_MSG : ASM_ERR_MSG + 20])

    @property
    def err_line(self):
        return self.mem[ASM_ERR_LINE_LO] | (self.mem[ASM_ERR_LINE_LO + 1] << 8)

    def check_clean_finish(self):
        assert not self.drive.bus_violations, self.drive.bus_violations
        assert (
            not self.drive.screen
        ), f"{len(self.drive.screen)} output bytes leaked to the screen"
        for lfn, f in self.drive.open_files.items():
            raise AssertionError(f"LFN {lfn} ({f['name']}) left open")
        assert self.mem[SRC_DEPTH] == 0, "source frame stack not empty"


def assemble(source, files=None, full=False, stop=None):
    """stop: "start" = RUN/STOP is down from the first line, "open" = it
    goes down when the output file is opened."""
    m = Machine(source, files or {})
    m.drive.full = full
    if stop == "start":
        m.mem[CIA1_PRB] = 0x7F
    m.stop_on_open = stop == "open"
    m.run()
    m.check_clean_finish()
    return m


def flatten(source, files):
    """Reference expansion of .include for equivalence checks."""
    out = []
    for line in source.split("\n"):
        s = line.strip().upper()
        if s.startswith(".INC"):
            name = line.split('"')[1]
            text = files[name].decode("latin1").replace("\r", "\n")
            out.append(flatten(text.rstrip("\n"), files))
        else:
            out.append(line)
    return "\n".join(out)


def expect_output(m, expected, what):
    assert m.status == 0, f"{what}: status={m.status} err={m.err_msg!r}"
    got = m.output
    assert got == expected, (
        f"{what}: output mismatch\n  got:      {got.hex(' ') if got else got}"
        f"\n  expected: {expected.hex(' ')}"
    )


def expect_error(m, msg, what, line=None):
    assert m.status == 1, f"{what}: expected error, got status={m.status}"
    assert m.err_msg == msg, f"{what}: err={m.err_msg!r}, expected {msg!r}"
    if line is not None:
        assert m.err_line == line, f"{what}: err line={m.err_line}, expected {line}"


def equivalence(what, source, files):
    """Assembling with includes must equal assembling the flattened source."""
    with_inc = assemble(source, files)
    flat = assemble(flatten(source, files))
    expect_output(flat, flat.output, what + " (flat baseline)")
    assert flat.status == 0, f"{what}: flat baseline failed: {flat.err_msg!r}"
    expect_output(with_inc, flat.output, what)
    return with_inc


def petscii(text):
    return text.replace("\n", "\r").encode("latin1")


def main():
    if not PRG.exists():
        sys.exit("build/modasm.prg not found — run: bash build_modules.sh")

    # 1. Baseline sanity: no includes.
    m = assemble("        *= $C000\nSTART:  LDA #$01\n        STA $D020\n        RTS\n")
    expect_output(m, bytes.fromhex("00c0a9018d20d060"), "baseline")
    print("ok: baseline (no includes)")

    # 2. Single include, labels crossing the file boundary both directions.
    files = {"SUB": petscii("LOOP:   DEX\n        BNE LOOP\n        RTS\n")}
    src = (
        "        *= $C000\n"
        "        LDX #$05\n"
        "        JSR LOOP\n"  # forward ref into the include
        "        JMP AFTER\n"
        '        .include "SUB"\n'
        "AFTER:  RTS\n"
    )
    m = equivalence("single include", src, files)
    expect_output(m, bytes.fromhex("00c0a2052008c04c0cc0cad0fd6060"), "single include")
    print("ok: single include, cross-file labels")

    # 3. Nested includes; inner .include is the outer file's LAST line
    #    (EOF pop cascade), innermost file has no trailing CR.
    files = {
        "F1": petscii('        LDA #$02\n        .include "F2"'),
        "F2": b"        LDA #$03\r        LDA #$04",  # no trailing CR
    }
    src = '        *= $C000\n        LDA #$01\n        .include "F1"\n        RTS\n'
    equivalence("nested + EOF cascade + no trailing CR", src, files)
    print("ok: nested includes, EOF cascade, missing trailing CR")

    # 4. Empty include file, and a file that is a single bare CR.
    files = {"MT": b"", "CR": b"\r"}
    src = (
        '        *= $C000\n        LDA #$01\n        .include "MT"\n'
        '        .include "CR"\n        RTS\n'
    )
    m = assemble(src, files)
    expect_output(m, bytes.fromhex("00c0a90160"), "empty includes")
    print("ok: empty include files")

    # 5. Text after the closing quote is ignored; same file included twice
    #    (LFN must be reusable after close).
    files = {"TW": petscii("        NOP\n")}
    src = (
        '        *= $C000\n        .include "TW" ; helpers\n'
        '        .include "TW"\n        RTS\n'
    )
    m = assemble(src, files)
    expect_output(m, bytes.fromhex("00c0eaea60"), "double include")
    print("ok: comment after include, same file twice")

    # 6. Deep nesting: 7 levels assemble, 8 levels report INCLUDE TOO DEEP.
    def chain(n):
        fs = {}
        for i in range(1, n):
            fs[f"D{i}"] = petscii(f'        LDA #${i:02X}\n        .include "D{i+1}"\n')
        fs[f"D{n}"] = petscii(f"        LDA #${n:02X}\n")
        return fs

    src = '        *= $C000\n        .include "D1"\n        RTS\n'
    m = equivalence("7-deep nesting", src, chain(7))
    print("ok: 7-deep nesting (maximum)")
    m = assemble(src, chain(8))
    expect_error(m, "INCLUDE TOO DEEP", "8-deep nesting")
    print("ok: 8-deep nesting rejected")

    # 7. Missing file → I/O ERROR, reported on the .include line.
    m = assemble('        *= $C000\n        NOP\n        .include "NOPE"\n')
    expect_error(m, "I/O ERROR", "missing file", line=3)
    print("ok: missing include file")

    # 8. Error line numbers are per-file: bad mnemonic on line 2 of the
    #    include reports line 2, not the position in the main source.
    files = {"BAD": petscii("        NOP\n        BOGUS $12\n")}
    m = assemble(
        "        *= $C000\n        NOP\n        NOP\n" '        .include "BAD"\n', files
    )
    assert (
        m.status == 1 and m.err_line == 2
    ), f"per-file line numbers: err={m.err_msg!r} line={m.err_line}, expected 2"
    print("ok: per-file error line numbers")

    # 9. After a clean include, a main-file error still reports the
    #    main-file line (counter restored from the frame).
    files = {"OK1": petscii("        NOP\n")}
    m = assemble(
        '        *= $C000\n        .include "OK1"\n        NOP\n' "        BOGUS\n",
        files,
    )
    assert (
        m.status == 1 and m.err_line == 4
    ), f"restored line numbers: err={m.err_msg!r} line={m.err_line}, expected 4"
    print("ok: parent line numbers restored after include")

    # 10. Over-long line inside an include → LINE TOO LONG, no hang.
    files = {"LNG": petscii("        NOP\n" + "        LDA #$01" + " " * 100 + "; x\n")}
    m = assemble('        *= $C000\n        .include "LNG"\n', files)
    expect_error(m, "LINE TOO LONG", "long line")
    print("ok: over-long include line")

    # 11. .include as the very last line of the main buffer.
    files = {"TAIL": petscii("        LDA #$07\n        RTS\n")}
    src = '        *= $C000\n        .include "TAIL"'  # no trailing newline
    m = assemble(src, files)
    expect_output(m, bytes.fromhex("00c0a90760"), "include on last buffer line")
    print("ok: include on the buffer's last line")

    # 12. A NUL byte inside an included file must not truncate the output.
    files = {"NUL": b"        LDA #$05\r\x00\r        LDA #$06\r"}
    src = '        *= $C000\n        .include "NUL"\n        RTS\n'
    m = assemble(src, files)
    expect_output(m, bytes.fromhex("00c0a905a90660"), "NUL byte in include")
    print("ok: NUL byte inside include does not truncate")

    # 13. Bigger combined program: data directives + code across 3 files,
    #     verified against the flattened equivalent.
    files = {
        "DATA": petscii(
            'MSG:\n        .text "HI"\n        .byte $00\n'
            "TAB:\n        .word MSG,TAB\n"
        ),
        "CODE": petscii(
            "PRINT:  LDA MSG\n        BEQ OUT1\n        JSR $FFD2\n" "OUT1:   RTS\n"
        ),
    }
    src = (
        "        *= $C000\n        JSR PRINT\n        RTS\n"
        '        .include "DATA"\n        .include "CODE"\n'
    )
    equivalence("mixed directives across files", src, files)
    print("ok: data + code directives across multiple files")

    # 14. Relative branch range. A branch whose offset is +128..+255 or
    #     -129..-256 has a hi byte of $00/$FF like an in-range one, so the
    #     check must also look at the sign of the lo byte.
    def nops(n):
        return "        NOP\n" * n

    # forward: BEQ over 120 NOPs = +120, fine; over 130 = +130, out of range
    src = "        *= $C000\n        BEQ FAR\n" + nops(120) + "FAR:    RTS\n"
    m = assemble(src)
    expect_output(m, bytes.fromhex("00c0f078") + b"\xea" * 120 + b"\x60", "BEQ +120")
    m = assemble("        *= $C000\n        BEQ FAR\n" + nops(130) + "FAR:    RTS\n")
    expect_error(m, "BRANCH RANGE", "BEQ +130", line=2)
    # backward: RTS; 125 NOPs; BNE BACK = -128, fine; 130 NOPs = -133, out of range
    src = "        *= $C000\nBACK:   RTS\n" + nops(125) + "        BNE BACK\n"
    m = assemble(src)
    expect_output(m, bytes.fromhex("00c060") + b"\xea" * 125 + b"\xd0\x80", "BNE -128")
    m = assemble("        *= $C000\nBACK:   RTS\n" + nops(130) + "        BNE BACK\n")
    expect_error(m, "BRANCH RANGE", "BNE -133", line=133)
    print("ok: relative branch range (lo-byte sign checked)")

    # 15. Symbol table past one 256-entry page of the hash index: forward
    #     and backward references on both sides of the boundary resolve,
    #     a duplicate of a first-page label defined in the second page is
    #     caught, and the 401st label overflows the table (SYM_MAX = 400).
    n = 300
    src = "        *= $1000\n" + "".join(
        f"S{i}:\n        JMP S{(i * 97 + 13) % n}\n" for i in range(n)
    )
    expected = bytearray(b"\x00\x10")
    for i in range(n):
        target = 0x1000 + 3 * ((i * 97 + 13) % n)
        expected += bytes([0x4C, target & 0xFF, target >> 8])
    expect_output(assemble(src), bytes(expected), "300 symbols")
    src = "        *= $1000\n" + "".join(f"S{i}:\n" for i in range(270)) + "S5:\n"
    expect_error(assemble(src), "SYMBOL ERROR", "duplicate on page 2", line=272)
    src = "        *= $1000\n" + "".join(f"S{i}:\n" for i in range(401))
    expect_error(assemble(src), "SYMBOL ERROR", "401 symbols", line=402)
    print("ok: symbol table beyond 256 entries, duplicate, overflow")

    # 16. Output errors only the drive's error channel reports: a full
    #     disk must fail the assembly, and an existing output file must be
    #     replaced rather than silently kept.
    src = "        *= $C000\n        RTS\n"
    m = assemble(src, full=True)
    expect_error(m, "I/O ERROR", "disk full")
    m = assemble(src, {"OUT": b"stale"})
    expect_output(m, bytes.fromhex("00c060"), "replace existing output")
    print("ok: disk full reported, existing output replaced")

    # 17. A directive after a label on the same line: the label names the
    #     data, and a label on an origin line names the NEW address.
    src = (
        "        *= $C000\n"
        "        LDA TABLE+1\n"
        "        LDX MSG\n"
        "TABLE:  .byte 1,2,3\n"
        'MSG:    .text "HI"\n'
        "WORDS:  .word TABLE,WORDS\n"
    )
    expect_output(
        assemble(src),
        bytes.fromhex("00c0 ad07c0 ae09c0 010203 4849 06c0 0bc0"),
        "label + directive",
    )
    m = assemble("START:  *= $C000\n        JMP START\n")
    expect_output(m, bytes.fromhex("00c04c00c0"), "label + *=")
    m = assemble("        NOP\nHERE:   .org $0810\n        JMP HERE\n")
    expected = bytes.fromhex("0108 ea") + bytes(14) + bytes.fromhex("4c1008")
    expect_output(m, expected, "label + mid-source .org")
    print("ok: label followed by a directive or origin on the same line")

    # 18. @local labels are scoped to the preceding global label: the same
    #     @name can be reused under each global, forward and backward
    #     references both work, and a local is invisible from another scope.
    src = (
        "        *= $C000\n"
        "FIRST:  LDX #2\n"
        "@loop:  DEX\n"
        "        BNE @Loop\n"  # names are case-insensitive
        "        BEQ @done\n"  # forward reference to a local
        "        NOP\n"
        "@done:  RTS\n"
        "SECOND: LDY #3\n"
        "@loop:  DEY\n"
        "        BNE @loop\n"
        "@done:  RTS\n"
    )
    expect_output(
        assemble(src),
        bytes.fromhex("00c0 a202 ca d0fd f001 ea 60 a003 88 d0fd 60"),
        "@local scopes",
    )
    m = assemble("        *= $C000\n@top:   NOP\n        JMP @top\n")
    expect_output(m, bytes.fromhex("00c0ea4c00c0"), "@local before any global")
    m = assemble("        *= $C000\nA1:\n@x:     NOP\nB1:     JMP @x\n")
    expect_error(m, "BAD OPERAND", "@local from another scope", line=4)
    m = assemble("        *= $C000\nA1:\n@x:     NOP\n@x:     NOP\n")
    expect_error(m, "SYMBOL ERROR", "duplicate @local in one scope", line=4)
    print("ok: @local labels scoped to the preceding global label")

    # 19. '<' / '>' take the lo / hi byte of the whole sum after them, with
    #     or without parentheses; offsets may be chained and spaced.
    src = (
        "        *= $C000\n"
        "        LDA #<(TABLE+10)\n"
        "        LDX #>(TABLE+$F5)\n"
        "        LDY #<MSG+1\n"  # <(MSG+1), not (<MSG)+1
        "        LDA #>TABLE+$F0\n"  # >(TABLE+$F0) carries into the hi byte
        "        .byte <TABLE-1, >( TABLE + 2 )\n"
        "        LDA TABLE + 2\n"
        "        LDA TABLE+1+1\n"
        "TABLE:  .byte 0\n"
        "MSG:    .byte 1\n"
    )
    expect_output(
        assemble(src),
        bytes.fromhex("00c0 a91a a2c1 a012 a9c1 0fc0 ad12c0 ad12c0 00 01"),
        "lo/hi of expressions",
    )
    m = assemble("        *= $C000\n        LDA #<(MSG+1\nMSG:    RTS\n")
    expect_error(m, "BAD OPERAND", "unclosed parenthesis", line=2)
    print("ok: < and > apply to a whole offset expression")

    # 20. Leftover text after an operand, a directive's values or a
    #     mnemonic is an error, not silently dropped; comments still work
    #     right after a statement, with or without a space.
    src = (
        "        *= $C000\n"
        "        RTS;done\n"
        "        LDA #1;c\n"
        "        .byte 1 , 2 ; c\n"
        '        .text "A,B" ; c\n'
        "        .word $1234;c\n"
        "        ASL A ; c\n"
        "        LDA ($10),Y  ; c\n"
    )
    expect_output(
        assemble(src),
        bytes.fromhex("00c0 60 a901 0102 412c42 3412 0a b110"),
        "statements followed by comments",
    )
    bad = [
        ("        LDA #1 2", "SYNTAX ERROR"),
        ("        LDA ($10),Y X", "SYNTAX ERROR"),
        ("        STA1 $D020", "BAD MNEMONIC"),
        ("        .byte 1 2", "SYNTAX ERROR"),
        ("        .word 1 X", "SYNTAX ERROR"),
        ('        .text "HI" X', "SYNTAX ERROR"),
        ("        .org $C000 X", "SYNTAX ERROR"),
        ("        *= $C000 X", "SYNTAX ERROR"),
        ("        .byte1", "SYNTAX ERROR"),
        ('        .include "TW" X', "SYNTAX ERROR"),
    ]
    files = {"TW": petscii("        NOP\n")}
    for line, msg in bad:
        m = assemble("        *= $C000\n" + line + "\n        RTS\n", files)
        expect_error(m, msg, f"trailing text: {line.strip()!r}", line=2)
    print("ok: trailing text after a statement is an error")

    # 21. The output is one contiguous image from the first output byte:
    #     a forward .org after code is padded with $00 so data loads where
    #     its label says, a backward one is an error (in pass 1, so no
    #     file is written), and code before the first .org loads at its
    #     own address.
    src = (
        "        *= $C000\n"
        "        RTS\n"
        "        .org $C004\n"
        "DATA:   .byte 1\n"
        "        LDA DATA\n"
    )
    expect_output(assemble(src), bytes.fromhex("00c0 60 000000 01 ad04c0"), "org gap")
    m = assemble("        *= $C000\n        RTS\n        .org $BFFF\n        RTS\n")
    expect_error(m, "ORG BACKWARDS", "backward org", line=3)
    assert m.output is None, "backward org must not write a file"
    m = assemble("        NOP\n        .org $0810\n        RTS\n")
    expected = bytes.fromhex("0108 ea") + bytes(14) + b"\x60"
    expect_output(m, expected, "code before the first .org")
    m = assemble("        .org $C000\nLBL:\n        .org $1000\n        RTS\n")
    expect_output(m, bytes.fromhex("0010 60"), "orgs before any output")
    m = assemble("LBL:\n")
    expect_output(m, bytes.fromhex("0108"), "no output bytes")
    print("ok: .org gaps padded, backward .org rejected, load address")

    # 22. PHASE ERROR: a forward reference sized ABS in pass 1 that
    #     resolves to zero page in pass 2 shifts every later label.  The
    #     first label after the divergence reports it, even when a later
    #     .org re-synchronises the PC (which hid it from the end-of-pass
    #     check); with no label in between, the .org padding absorbs it.
    src = "        *= $0080\n        LDA ZPV\nMID:    RTS\nZPV:    .byte 0\n"
    expect_error(assemble(src), "PHASE ERROR", "phase, no org", line=3)
    src = (
        "        *= $0080\n        LDA ZPV\nMID:    RTS\n"
        "        .org $0090\nZPV:    .byte 0\n"
    )
    expect_error(assemble(src), "PHASE ERROR", "phase hidden by .org", line=3)
    src = "        *= $0080\n        LDA ZPV\n        .org $0090\nZPV:    .byte 7\n"
    expected = bytes.fromhex("8000 a590") + bytes(14) + b"\x07"
    expect_output(assemble(src), expected, "divergence absorbed by .org")
    print("ok: phase errors caught per label")

    # 23. The manual's complete example (section 13) assembles, taken
    #     verbatim from docs/assembler_manual.md, to the expected bytes:
    #     BASIC stub "2024 SYS 2061", then main at $080D.
    manual = (REPO / "docs" / "assembler_manual.md").read_text(encoding="utf-8")
    example = manual.split("## 13. A Complete Example", 1)[1]
    example = example.split("```\n", 2)[1]
    expected = bytes.fromhex(
        "0108"  # load address $0801
        "0b08 e807 9e 32303631 00 0000"  # BASIC stub
        "a227"  # main: ldx #39
        "a920 9d0004 a90e 9d00d8 ca 10f3"  # @loop ... bpl @loop
        "60"  # rts
    )
    expect_output(assemble(example), expected, "manual section 13 example")
    print("ok: the manual's complete example")

    # 24. Errors that only show once every label is known (an undefined
    #     label, a branch out of range, a phase error) must be reported
    #     before the output file is opened: the open replaces an existing
    #     file ("@0:"), so failing after it used to leave a truncated PRG
    #     where the last good build was.
    good = bytes.fromhex("00c0 a901 60")
    for src, err in (
        ("*=$C000\n jmp nowhere\n", "BAD OPERAND"),
        ("*=$C000\n bne far\n*=$C100\nfar: rts\n", "BRANCH RANGE"),
        ("*=$C000\n lda zp\n rts\n*=$C010\n*=$0010\nzp: .byte 0\n", None),
    ):
        m = Machine(src.upper(), {"OUT": good})
        m.run()
        m.check_clean_finish()
        assert m.status == 1, f"{src!r}: expected an error"
        if err:
            assert m.err_msg == err, f"{src!r}: {m.err_msg!r}"
        assert m.output == good, f"{src!r}: the existing output was touched"
    # ...and a clean source still replaces it, includes and all
    m = assemble(
        '*=$C000\n.include "I"\n rts\n'.upper(), {"OUT": good, "I": b" LDA #2\r"}
    )
    expect_output(m, bytes.fromhex("00c0 a902 60"), "clean build replaces the file")
    print("ok: a failed assembly leaves the previous output file alone")

    # 25. A value that does not fit where it is going is a VALUE ERROR, not
    #     its low byte or low word: one-byte operands and .byte items, hex
    #     literals over 4 digits, decimals over 65535.  Nothing is written.
    for stmt in (
        " lda #$1234",
        " lda #300",
        " .byte 1,300",
        " lda ($1234),y",
        " lda ($1234,x)",
        " .word $12345",
        " .word 70000",
    ):
        m = assemble("*=$C000\n" + stmt.upper() + "\n")
        expect_error(m, "VALUE ERROR", stmt, line=2)
        assert m.output is None, f"{stmt!r}: output written"
    src = "*=$C000\n lda #255\n lda #<far\n lda #>far\n .byte 255\n .word 65535,$ffff\nfar: rts\n"
    expect_output(
        assemble(src.upper()),
        bytes.fromhex("00c0 a9ff a90b a9c0 ff ffff ffff 60"),
        "values at the top of their range",
    )
    print("ok: out-of-range values are errors, not truncated")

    # 26. SHIFT+letter ($C1-$DA) is the keyboard's other case: mnemonics,
    #     labels, index registers and hex digits accept it like $41-$5A.
    def shifted(text):
        return "".join(chr(ord(c) | 0x80) if c.isalpha() else c for c in text.upper())

    src = "*=$C000\n" + shifted("start: lda #$ff\n sta $d020,x\n jmp start\n")
    expect_output(
        assemble(src),
        bytes.fromhex("00c0 a9ff 9d20d0 4c00c0"),
        "shifted source",
    )
    src = "*=$C000\n" + shifted("loop:") + " NOP\n JMP LOOP\n"
    expect_output(assemble(src), bytes.fromhex("00c0 ea 4c00c0"), "label case folds")
    print("ok: shifted letters assemble like unshifted ones")

    # 27. Equates: "name = value" defines a name that is not a place in the
    #     program.  A value under $100 selects zero-page modes, like any
    #     other; spaces around the "=" are optional.
    src = (
        "BORDER = $D020\nWHITE=1\nZP  =  $FB   ; A POINTER\nNEXT = BORDER+1\n"
        "LOB = <BORDER\nHIB = >BORDER\n"
        "        *= $C000\nHERE = *\n"
        "START:  LDA #WHITE\n        STA BORDER\n        STA NEXT\n"
        "        STA ZP\n        LDA (ZP),Y\n        LDX #LOB\n        LDY #HIB\n"
        "        JMP HERE\n"
    )
    expect_output(
        assemble(src),
        bytes.fromhex("00c0 a901 8d20d0 8d21d0 85fb b1fb a220 a0d0 4c00c0"),
        "equates",
    )
    # an equate opens no @local scope: @L still belongs to OUTER
    src = "*=$C000\nOUTER: LDX #3\n@L: DEX\nCOUNT = 3\n BNE @L\n RTS\n"
    expect_output(
        assemble(src), bytes.fromhex("00c0 a203 ca d0fd 60"), "equate inside a scope"
    )
    # used before it is defined: fine as a 16-bit address...
    src = "*=$C000\n STA LATE\n RTS\nLATE = $D021\n"
    expect_output(assemble(src), bytes.fromhex("00c0 8d21d0 60"), "late equate")
    # ...but a late zero-page one was sized as 16 bits in pass 1
    src = "*=$C000\n STA LATE\nMID: RTS\nLATE = $FB\n"
    expect_error(assemble(src), "PHASE ERROR", "late zero-page equate", line=3)
    for src, err, line in (
        ("X = 1\nX = 2\n", "SYMBOL ERROR", 2),  # defined twice
        ("*=$C000\nX: RTS\nX = 2\n", "SYMBOL ERROR", 3),  # ...or a label already
        ("X = Y+1\nY = 2\n", "SYMBOL ERROR", 1),  # its value is not known yet
        ("X =\n", "VALUE ERROR", 1),
        ("X = 1 2\n", "SYNTAX ERROR", 1),
    ):
        m = assemble(src)
        expect_error(m, err, src, line=line)
        assert m.output is None, f"{src!r}: output written"
    print("ok: equates")

    # 28. Character literals, negative values, and * for the address of the
    #     statement (or of the item, in a .byte / .word list).
    src = (
        "*=$C000\n LDA #'A'\n CMP #'A'+1\n LDX #' '\n LDY #';'  ; A SEMICOLON\n"
        " .BYTE 'A','B',''','Z\n"
    )
    expect_output(
        assemble(src),
        bytes.fromhex("00c0 a941 c942 a220 a03b 41 42 27 5a"),
        "character literals",
    )
    src = (
        "*=$C000\n LDA #-1\n LDX #-128\n LDY #1-2\n LDA #<-2\n"
        " .BYTE -1,5-10\n .WORD -2,-$100\n LDA -1\n"
    )
    expect_output(
        assemble(src),
        bytes.fromhex("00c0 a9ff a280 a0ff a9fe ff fb feff 00ff adffff"),
        "negative values",
    )
    for stmt in (" LDA #-129", " .BYTE -200", " LDA #$FFFF", " LDA #$FF80"):
        expect_error(assemble("*=$C000\n" + stmt + "\n"), "VALUE ERROR", stmt, line=2)
    src = (
        "*=$C000\nLOOP: JMP *\n BNE *+2\n BEQ *-2\n .WORD *,*\n .BYTE <*,>*\n"
        " *= *+2\n LDA #<(*+1)\n"
    )
    expect_output(
        assemble(src),
        bytes.fromhex("00c0 4c00c0 d000 f0fc 07c0 09c0 0b c0 0000 a910"),
        "* is the current address",
    )
    for stmt in (" LDA #'", " LDA #-", " LDA #'A'B"):
        m = assemble("*=$C000\n" + stmt + "\n")
        assert m.status == 1 and m.err_line == 2, f"{stmt!r}: {m.err_msg!r}"
    print("ok: character literals, negative values and *")

    # 29. A shift or rotate with no operand works on the accumulator.
    src = "*=$C000\n ASL\n LSR\n ROL  ; COMMENT\n ROR\n ASL A\n ASL $10\n INX\n"
    expect_output(
        assemble(src), bytes.fromhex("00c0 0a 4a 2a 6a 0a 0610 e8"), "bare ASL"
    )
    expect_error(assemble("*=$C000\n LDA\n"), "BAD ADDR MODE", "bare LDA", line=2)
    print("ok: ASL / LSR / ROL / ROR without an operand")

    # 30. RUN/STOP ends an assembly while nothing has been written; once
    #     the output file is open the assembly runs to its end, so that a
    #     half-written file never replaces the last good build.
    good = bytes.fromhex("00c0 a901 60")
    src = "*=$C000\n LDA #2\n RTS\n"
    m = assemble(src, {"OUT": good}, stop="start")
    expect_error(m, "STOPPED", "RUN/STOP from the start", line=1)
    assert m.output == good, "the existing output was touched"
    m = assemble('*=$C000\n.INCLUDE "I"\n RTS\n', {"I": b" NOP\r" * 40}, stop="start")
    expect_error(m, "STOPPED", "RUN/STOP, with an include")
    m = assemble(src, {"OUT": good}, stop="open")
    expect_output(m, bytes.fromhex("00c0 a902 60"), "RUN/STOP while writing")
    print("ok: RUN/STOP stops an assembly, but not while it writes")

    print("\nall include tests passed")


if __name__ == "__main__":
    main()
