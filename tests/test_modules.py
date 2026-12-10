#!/usr/bin/env python3
"""End-to-end tests for the buffer-rewriting modules.

Runs the real assembled C64 modules (build/*.prg) on an emulated 6502
(py65) against an in-memory gap buffer, exactly as the editor calls them:
parameter block at $0212, editor gap pointers in zero page $02-$05.

Covers MODTOK/MODDET (tokenize + detokenize round trip, REM/DATA literals,
MODTOK writing the PRG to the output channel from either side of the gap,
its up-front check that the program would load again, lines too long for
its line buffer, write errors), MODREN (ON...GOTO lists, a split gap, the
in-place overtake guard), MODSFR (find / find next / replace / delete, case
folding, the gap-full guard), driven by a scripted GETIN key queue,
MODSCT (the script tokenizer; REU DMA emulated on writes to $DF01), and
MODDIS (a final instruction cut short by the end of the binary, output
truncated at a line boundary when it outgrows the buffer).

Usage:
    bash make_petproject.sh      # produces build/*.prg
    python3 tests/test_modules.py

Requires: pip install py65
"""

import sys
from pathlib import Path

from py65.devices.mpu6502 import MPU

REPO = Path(__file__).resolve().parent.parent
BUILD = REPO / "build"

BUF = 0x3000
BUF_END = 0x9000  # 24 K; the C64 editor's own buffer is a little larger
RETURN_TO = 0xCFF0  # sentinel return address for the module's RTS
GETIN = 0xFFE4
CHROUT = 0xFFD2
READST = 0xFFB7
JIFFY_LO = 0xA2
KEY_STOP = 0x03

# MODTOK: MOD_COMMAND values and the statuses it returns
TOK_CHECK, TOK_WRITE = 0, 1
TOK_OK, TOK_TOO_LARGE, TOK_WRITE_ERR = 0x00, 0x03, 0x06


def reu_dma(mem, reu):
    """Perform the transfer just started by a write to the REU command
    register $DF01 (stash/fetch only, both addresses incrementing)."""
    cmd = mem[0xDF01]
    c64 = mem[0xDF02] | (mem[0xDF03] << 8)
    ext = mem[0xDF04] | (mem[0xDF05] << 8) | (mem[0xDF06] << 16)
    n = (mem[0xDF07] | (mem[0xDF08] << 8)) or 0x10000
    for i in range(n):
        a, r = (c64 + i) & 0xFFFF, (ext + i) % len(reu)
        if cmd & 3 == 0:
            reu[r] = mem[a]
        elif cmd & 3 == 1:
            mem[a] = reu[r]
        else:
            raise AssertionError(f"REU command ${cmd:02x} not emulated")
    mem[0xDF01] = cmd & 0x7F  # transfer done: execute bit clears


def run_module(
    name,
    pre,
    post=b"",
    buf_end=BUF_END,
    max_steps=50_000_000,
    keys=None,
    fill=None,
    reu=None,
    command=0,
    out=None,
    fail_after=None,
    guard=None,
):
    """Run module `name` on the gap buffer [pre | gap | post].

    With `keys`, GETIN ($FFE4) returns those PETSCII codes one per call,
    then STOP; the jiffy clock at $A2 ticks so timed waits finish. With
    `reu` (a bytearray), a write to $DF01 runs that DMA against it. With
    `fill`, the module's 4 K region is pre-filled with that byte, standing
    in for whatever a previously loaded module left past the image.
    `command` is MOD_COMMAND. With `out` (a bytearray), CHROUT appends to it
    and READST returns 0 - or $83 once `fail_after` bytes have been written.
    `guard` is an address to put a CR at (see tokenize).

    Returns (status, linear output or None, memory).
    """
    prg = (BUILD / f"{name}.prg").read_bytes()
    load = prg[0] | (prg[1] << 8)
    m = MPU()
    mem = m.memory
    if fill is not None:
        mem[load : load + 0x1000] = [fill] * 0x1000
    mem[load : load + len(prg) - 2] = list(prg[2:])

    gs = BUF + len(pre)
    ge = buf_end - len(post)
    mem[BUF:gs] = list(pre)
    mem[ge:buf_end] = list(post)
    if guard is not None:
        mem[guard : guard + 2] = [0x0D, 0x54]  # CR, then a "T" nobody should read

    def w16(addr, val):
        mem[addr] = val & 0xFF
        mem[addr + 1] = val >> 8

    mem[0x0212] = 0x4D  # MOD_MAGIC
    mem[0x0213] = command  # MOD_COMMAND
    mem[0x021C] = 8  # MOD_DRIVE
    mem[0x021D] = 0  # MOD_DIALECT
    mem[0x021E] = 0xFF  # MOD_STATUS
    w16(0x0214, BUF)
    w16(0x0216, gs)
    w16(0x0218, ge)
    w16(0x021A, buf_end)
    w16(0x02, gs)  # editor GAP_START
    w16(0x04, ge)  # editor GAP_END

    # Kernal: every entry is an RTS; GETIN returns "no key".
    for a in range(0xE000, 0x10000):
        mem[a] = 0x60
    mem[GETIN : GETIN + 3] = [0xA9, 0x00, 0x60]
    mem[0xDC01] = 0xFF  # keyboard matrix: no key down (MODASM reads STOP)

    m.sp = 0xFF
    m.stPush((RETURN_TO - 1) >> 8)
    m.stPush((RETURN_TO - 1) & 0xFF)
    m.pc = load
    keys = None if keys is None else list(keys)
    for n in range(max_steps):
        if m.pc == RETURN_TO:
            break
        if out is not None:
            if m.pc == CHROUT:
                out.append(m.a)  # and on to the RTS there
            elif m.pc == READST:
                failed = fail_after is not None and len(out) >= fail_after
                m.a = 0x83 if failed else 0
                m.p &= ~(m.ZERO | m.NEGATIVE)
                m.p |= (m.ZERO if m.a == 0 else 0) | (m.a & m.NEGATIVE)
                ret = m.stPop() | (m.stPop() << 8)
                m.pc = ret + 1
                continue
        if keys is not None:
            if not n & 63:
                mem[JIFFY_LO] = (mem[JIFFY_LO] + 1) & 0xFF
            if m.pc == GETIN:
                m.a = keys.pop(0) if keys else KEY_STOP
                m.p &= ~(m.ZERO | m.NEGATIVE)
                m.p |= (m.ZERO if m.a == 0 else 0) | (m.a & m.NEGATIVE)
                ret = m.stPop() | (m.stPop() << 8)
                m.pc = ret + 1
                continue
        m.step()
        if reu is not None and mem[0xDF01] & 0x80:
            reu_dma(mem, reu)
    else:
        raise AssertionError(f"{name}: runaway at ${m.pc:04x}")

    status = mem[0x021E]
    if status != 0x02:
        return status, None, mem
    new_end = mem[0x021F] | (mem[0x0220] << 8)
    return status, bytes(mem[BUF:new_end]), mem


def check(cond, what):
    assert cond, what
    print(f"ok: {what}")


def walk(prg):
    """Check a BASIC PRG's structure; return its lines as (number, body)."""
    assert prg[:2] == b"\x01\x08", f"load address: {prg[:2]!r}"
    lines, pos = [], 2
    while True:
        link = prg[pos] | (prg[pos + 1] << 8)
        if link == 0:
            assert pos + 2 == len(prg), "bytes after the end marker"
            return lines
        end = prg.index(0, pos + 4)
        assert link == 0x0801 + end + 1 - 2, f"link of the line at {pos}"
        lines.append((prg[pos + 2] | (prg[pos + 3] << 8), prg[pos + 4 : end]))
        pos = end + 1


def tokenize(pre, post=b"", buf_end=BUF_END, fail_after=None, **kw):
    """Save [pre | gap | post] the way the editor does: MODTOK's check,
    then, if that passes, its write. As in the editor, the byte after the
    text holds a CR (and here the one after that a letter). Returns (status, the PRG written or None, memory).
    """
    guard = buf_end if post else BUF + len(pre)

    def run(command, out):
        prg = (BUILD / "modtok.prg").read_bytes()
        assert guard < (prg[0] | (prg[1] << 8)) or guard >= 0xD000
        return run_module(
            "modtok",
            pre,
            post,
            buf_end=buf_end,
            command=command,
            out=out,
            fail_after=fail_after,
            guard=guard,
            **kw,
        )

    out = bytearray()
    st, _, mem = run(TOK_CHECK, out)
    assert not out, "the check wrote to the file"
    text = bytes(mem[BUF : BUF + len(pre)]) + bytes(mem[buf_end - len(post) : buf_end])
    assert text == pre + post, "the check changed the text"
    if st != TOK_OK:
        return st, None, mem
    st, _, mem = run(TOK_WRITE, out)
    text = bytes(mem[BUF : BUF + len(pre)]) + bytes(mem[buf_end - len(post) : buf_end])
    assert text == pre + post, "the write changed the text"
    if st == TOK_OK:
        walk(out)
    return st, bytes(out), mem


def test_tokenize_round_trip():
    cases = [
        # graphics and shifted letters after REM stay literal
        b'10 REM \xc0\xc0\xa0 HI \xc1\xc2\r20 PRINT"\xc1":GOTO10\r',
        # DATA literal up to an unquoted ':'; a quoted ':' doesn't end it
        b'10 DATA A\xc1B,"X:Y",\xc0:PRINT"\xc1"\r20 X=1:DATA \xb0\xc5\r30 END\r',
        b'10 FORI=1TO9:NEXT\r20 ?"HI";:REM\r',
    ]
    for src in cases:
        st, tok, _ = tokenize(src)
        assert st == TOK_OK, f"modtok status ${st:02x} for {src!r}"
        st, back, _ = run_module("moddet", tok)
        assert st == 0x02, f"moddet status ${st:02x}"
        expected = src.replace(b"?", b"PRINT")
        assert back == expected, f"round trip:\n  {src!r}\n  {back!r}"
    print("ok: tokenize/detokenize round trip (REM, DATA, strings, ?)")


def test_tokenize_from_both_sides_of_the_gap():
    src = b'10 PRINT"A":GOTO 30\r20 REM TWO\r\r30 FOR I=1 TO 9:NEXT\r40 END\r'
    st, ref, _ = tokenize(src)
    assert st == TOK_OK
    numbers = [n for n, _ in walk(ref)]
    check(numbers == [10, 20, 30, 40], "a program tokenizes to its four lines")
    # the gap at every line start: same file
    starts = [i + 1 for i, c in enumerate(src) if c == 0x0D] + [0]
    same = all(tokenize(src[:i], src[i:])[1] == ref for i in starts)
    check(same, "wherever the gap is, the text either side of it is one program")
    # a last line without a CR, ending at the gap and at the end of the buffer
    cut = src[:-1]
    st1, a, _ = tokenize(cut)
    st2, b, _ = tokenize(cut[:20], cut[20:])
    check(
        st1 == TOK_OK and st2 == TOK_OK and a == ref and b == ref,
        "a last line with no CR is still a line",
    )
    # ... and what lies beyond the CR after the text is not read as more
    # of it (tokenize puts a "T" there)
    st, out, _ = tokenize(b"10 PRIN")
    check(st == TOK_OK and walk(out) == [(10, b"PRIN")], "nothing past the end is read")


def test_tokenize_checks_before_writing():
    # The PRG has to fit the buffer to be loaded again, and so has the
    # listing MODDET makes of it. With no room to spare the save is
    # refused before a byte is written (tokenize asserts that).
    src = b"".join(b'%d A$="XYZ"\r' % i for i in range(10, 400, 10))
    st, out, _ = tokenize(src, buf_end=BUF + len(src) + 2)
    check(
        st == TOK_TOO_LARGE and out is None,
        "a program too big to load again is refused",
    )
    end = BUF + len(src) + 60
    st, out, _ = tokenize(src, buf_end=end)
    st2, back, _ = (
        run_module("moddet", out, buf_end=end) if st == TOK_OK else (0, b"", 0)
    )
    check(
        st == TOK_OK and st2 == 0x02 and back == src,
        "with a little room it is written, and loads back",
    )
    # a write error part-way: reported with the drive's status byte
    st, out, mem = tokenize(src, fail_after=100)
    check(
        st == TOK_WRITE_ERR and mem[0x021F] == 0x83 and len(out) < 130,
        "a write error stops the save at the end of that line",
    )


def test_tokenize_long_lines():
    # A line is buffered so its link can go out first; one that outgrows
    # the buffer is tokenized a second time straight to the file.
    def prog(n):
        return b'10 A=1\r20 PRINT"' + b"X" * n + b'":GOTO 10\r30 END\r'

    ok = True
    for n in (230, 238, 239, 240, 241, 300, 700):
        st, out, _ = tokenize(prog(n))  # walk() checks every link
        lines = walk(out) if st == TOK_OK else []
        ok &= [x for x, _ in lines] == [10, 20, 30]
        ok &= lines[1][1] == b'\x99"' + b"X" * n + b'":\x89 10'
    check(ok, "lines around and past 256 bytes keep their link words right")
    st, out, _ = tokenize(b"10 REM " + b"Y" * 600)
    check(
        st == TOK_OK and walk(out) == [(10, b"\x8f " + b"Y" * 600)],
        "also a long last line with no CR",
    )


def test_tokenize_large_program():
    # A listing far bigger than half the buffer. (Tokenizing used to
    # happen inside the buffer, and such a program could not be saved.)
    line = b'%d PRINT"HELLO WORLD";A$:GOSUB 1000:IF X=1 THEN GOTO 20\r'
    src = b"".join(line % i for i in range(10, 3600, 10))
    assert len(src) > 20000
    st, out, _ = tokenize(src)
    st_ref, ref, _ = tokenize(src, buf_end=0xBF00)
    check(
        st == TOK_OK and st_ref == TOK_OK and out == ref,
        "a 20K listing tokenizes, byte for byte as with room to spare",
    )
    st, back, _ = run_module("moddet", out)
    check(st == 0x02 and back == src, "and detokenizes back to the same text")
    # '?' grows to PRINT on the way back: with the buffer nearly full the
    # listing would no longer fit, so the save is refused up front (not
    # written and then impossible to open).
    src = b"".join(b"%d ?A:?B:?C\r" % i for i in range(1, 300))
    end = BUF + len(src) + 100
    st, out, _ = tokenize(src, buf_end=end)
    check(
        st == TOK_TOO_LARGE and out is None,
        "a save whose listing could not be loaded again is refused",
    )
    st, out, _ = tokenize(src, buf_end=end + 4000)
    st2, back, _ = run_module("moddet", out, buf_end=end + 4000)
    check(
        st == TOK_OK and st2 == 0x02 and back == src.replace(b"?", b"PRINT"),
        "and goes through once there is room for the longer listing",
    )
    # the exact answer, not just the quick bound: one byte either side
    need = max(len(out), len(back)) + 2
    fits = [tokenize(src, buf_end=BUF + need + d)[0] for d in (-40, 400)]
    check(fits == [TOK_TOO_LARGE, TOK_OK], "the check follows the real sizes")


KEYWORDS = [
    "END",
    "FOR",
    "NEXT",
    "DATA",
    "INPUT#",
    "INPUT",
    "DIM",
    "READ",
    "LET",
    "GOTO",
    "RUN",
    "IF",
    "RESTORE",
    "GOSUB",
    "RETURN",
    "REM",
    "STOP",
    "ON",
    "WAIT",
    "LOAD",
    "SAVE",
    "VERIFY",
    "DEF",
    "POKE",
    "PRINT#",
    "PRINT",
    "CONT",
    "LIST",
    "CLR",
    "CMD",
    "SYS",
    "OPEN",
    "CLOSE",
    "GET",
    "NEW",
    "TAB(",
    "TO",
    "FN",
    "SPC(",
    "THEN",
    "NOT",
    "STEP",
    "+",
    "-",
    "*",
    "/",
    "^",
    "AND",
    "OR",
    ">",
    "=",
    "<",
    "SGN",
    "INT",
    "ABS",
    "USR",
    "FRE",
    "POS",
    "SQR",
    "RND",
    "LOG",
    "EXP",
    "COS",
    "SIN",
    "TAN",
    "ATN",
    "PEEK",
    "LEN",
    "STR$",
    "VAL",
    "ASC",
    "CHR$",
    "LEFT$",
    "RIGHT$",
    "MID$",
    "GO",
    "ASSEMBLE",
    "INCLUDE",
    "RUNPROG",
    "SCRATCH",
    "DELETE",
    "EXISTS",
    "RENAME",
    "STATUS",
    "DRIVE",
    "ONERR",
    "PAUSE",
    "COPY",
    "DIR",
]


def body(out):
    """The token bytes of a one-line program: drop header, link, line no."""
    return out[6:-3]


def test_every_keyword():
    # tokens $80-$D8 in order; each keyword alone on a line
    for tok, kw in enumerate(KEYWORDS, 0x80):
        src = b"10 " + kw.encode() + b"\r"
        st, out, _ = tokenize(src)
        assert st == TOK_OK and body(out) == bytes([tok]), f"{kw}: {out!r}"
        st, back, _ = run_module("moddet", out)
        assert st == 0x02 and back == src, f"{kw}: {back!r}"
    print("ok: every keyword tokenizes to its token and back")


def test_extended_keywords_only_as_statements():
    def ext(out):
        return [b for b in body(out) if 0xCC <= b <= 0xD8]

    # as variables, PETProject's keywords stay letters a stock C64 can run
    st, out, _ = tokenize(b"10 DRIVE=8:PRINT STATUS:A=COPY+1\r")
    check(st == TOK_OK and ext(out) == [], "extended keywords as variables stay text")
    # as statements (line start, after ':' and THEN) they still tokenize
    st, out, _ = tokenize(b'10 DRIVE 9: STATUS:RUNPROG"X"\r')
    check(
        st == TOK_OK and ext(out) == [0xD4, 0xD3, 0xCE],
        "extended keywords as statements tokenize",
    )
    st, out, _ = tokenize(b'10 IF X THEN DELETE"A":PRINT":DRIVE"\r')
    check(
        st == TOK_OK and ext(out) == [0xD0] and body(out)[4:7] == b"\xa7 \xd0",
        "after THEN, not after a ':' inside a string",
    )


def test_shifted_abbreviations():
    # A shifted letter ends an abbreviation; the first entry in the
    # longest-first table that it fits wins (G<shift-O> is GOSUB, not GOTO).
    src = b"10 G\xcf20:P\xd2A:L\xc9:F\xcfI:NE\xd8:S\xd4:R\xc5\r"
    st, out, _ = tokenize(src)
    want = b"\x8d20:\x98A:\x9b:\x81I:\x82:\xd3:\x8c"
    check(st == TOK_OK and body(out) == want, "shifted-letter abbreviations")
    # A shifted letter EQUAL to a keyword's final char is not an
    # abbreviation (F<shift-N> is not FN, T<shift-O> is not TO): that entry
    # doesn't match, and the search moves on. T<shift-O> used to compare on
    # past the keyword table's end into whatever memory followed it.
    st, out, _ = tokenize(b"10 PRINTF\xce(1)\r")
    check(st == TOK_OK and body(out) == b"\x99F\xce(1)", "F<shift-N> stays literal")
    st, out, _ = tokenize(b"10 FORI=1T\xcf9\r", max_steps=200_000)
    check(
        st == TOK_OK and body(out) == b"\x81I\xb21T\xcf9",
        "T<shift-O> stays literal and stays inside the table",
    )
    # keywords typed with a shifted final letter, garbage after the table
    for kw in (b"TO", b"FN", b"OR", b"IF", b"AND", b"NOT", b"END"):
        src = b"10 X=" + kw[:-1] + bytes([kw[-1] | 0x80]) + b"\r"
        st, out, _ = tokenize(src, max_steps=200_000, fill=0x41)
        assert st == TOK_OK and body(out).endswith(src[5:-1]), f"{src!r}: {out!r}"
    print("ok: shifted final letters never complete a keyword")


def test_tokenize_page_boundaries():
    # the check's scan goes a page at a time: lengths around page
    # multiples, either side of the gap, with and without room to spare
    line = b'10 PRINT"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789":GOTO10\r'
    for n in (1, 255, 256, 257, 512, 513):
        src = (line * (n // len(line) + 1))[:n]
        st, out, _ = tokenize(src)
        assert st == TOK_OK, f"len {n}: status ${st:02x}"
        st, back, _ = run_module("moddet", out)
        assert st == 0x02, f"len {n}: moddet status ${st:02x}"
        # the cut-off last line has no CR, so compare by re-tokenizing
        st, again, _ = tokenize(back)
        assert again == out, f"len {n}: re-tokenize differs"
        cut = src.rfind(b"\r") + 1  # the gap goes at a line start
        st, split, _ = tokenize(src[:cut], src[cut:])
        assert split == out, f"len {n}: differs with the text split"
        # The PRG is a few bytes longer than this text: it could not be
        # loaded into a buffer the text only just fits.
        st, tight, _ = tokenize(src, buf_end=BUF + n + 3)
        assert st == TOK_TOO_LARGE and tight is None, f"len {n}: tight buffer"
    print("ok: tokenize across page boundaries")


def run_sct(src):
    """Tokenize script `src` with MODSCT; return the tokenized program
    from the REU script slot ($000000, length from the metadata block)."""
    reu = bytearray(0x20000)
    st, _, _ = run_module("modsct", src, reu=reu)
    assert st == 0x05, f"modsct status ${st:02x} for {src!r}"
    meta = reu[0x8100 : 0x8100 + 6]
    assert meta[:2] == b"SC", f"metadata {bytes(meta)!r}"
    return bytes(reu[: meta[2] | (meta[3] << 8)])


def test_script_then_extended_keyword():
    # After THEN, BASIC's IF jumps straight to $A7ED, bypassing IGONE, and
    # $A7ED raises ?SYNTAX ERROR for the extended tokens: MODSCT puts a ':'
    # in front so NEWSTT dispatches the token through IGONE instead.
    st_src = b'10 EXISTS "DEMO"\r20 IF EX=1 THEN DELETE "DEMO"\r30 END\r'
    out = run_sct(st_src)
    check(b'\xa7 :\xd0 "DEMO"' in out, "THEN <extended keyword> gets a ':'")
    # line links still chain to the end marker with the extra byte
    a, n = 0x0801, 0
    while True:
        link = out[a - 0x0801] | (out[a - 0x0800] << 8)
        if link == 0:
            break
        a, n = link, n + 1
    check(n == 3 and a - 0x0801 == len(out) - 2, "link words count the ':'")
    # modsct keeps spaces and writes no load address: a one-line body is
    # out[4:-3] (link, line number / terminator, end marker)
    cases = [
        (b"10 IF X THEN ONERR 100\r", b"\x8b X \xa7 :\xd5 100"),
        (b"10 IFXTHENDIR\r", b"\x8bX\xa7:\xd8"),  # no spaces either
        (b"10 IF X THEN IF Y THEN DIR\r", b"\x8b X \xa7 \x8b Y \xa7 :\xd8"),
        (b"10 IF X THEN 100\r", b"\x8b X \xa7 100"),  # line number
        (b"10 IF X GOTO 100\r", b"\x8b X \x89 100"),  # no THEN
        (b"10 IF X THEN PRINT\r", b"\x8b X \xa7 \x99"),  # stock keyword
        (b"10 IF X THEN X=1:DIR\r", b"\x8b X \xa7 X\xb21:\xd8"),
        (b"10 REM THEN DIR\r", b"\x8f THEN DIR"),  # REM stays literal
        (b'10 PRINT "THEN DIR"\r', b'\x99 "THEN DIR"'),
        (b"10 DATA THEN DIR\r", b"\x83 THEN DIR"),
        (b"10 X=1:DIR\r", b"X\xb21:\xd8"),
    ]
    for src, want in cases:
        out = run_sct(src)
        assert out[4:-3] == want, f"{src!r}: {out!r}"
    print("ok: only an extended keyword right after THEN gets a ':'")


def test_renumber():
    src = b"5 ON X GOTO 7, 9 ,5\r7 GOSUB 9\r9 IF A THEN 5\r"
    expected = b"10 ON X GOTO 20, 30 ,10\r20 GOSUB 30\r30 IF A THEN 10\r"
    st, out, _ = run_module("modren", src)
    check(st == 0x02 and out == expected, "renumber: ON...GOTO list, GOSUB, THEN")
    st, out, _ = run_module("modren", src[:12], src[12:])
    check(st == 0x02 and out == expected, "renumber: cursor mid-buffer (split gap)")


def test_renumber_duplicates():
    # A line's own number is assigned by position, so lines that share a
    # number (or are out of order) each get the next one; references still
    # go to the first line that had the old number.
    st, out, _ = run_module("modren", b"10 PRINT\r10 PRINT\r20 GOTO 10\r20 END\r")
    check(
        st == 0x02 and out == b"10 PRINT\r20 PRINT\r30 GOTO 10\r40 END\r",
        "renumber: duplicate line numbers come out distinct",
    )
    st, out, _ = run_module("modren", b"10 A=1\r20 B=2\r15 C=3\r20 GOTO 15\r")
    check(
        st == 0x02 and out == b"10 A=1\r20 B=2\r30 C=3\r40 GOTO 30\r",
        "renumber: out-of-order lines are numbered in sequence",
    )
    # a line pass 1 skips (no space after its number) keeps the old lookup
    st, out, _ = run_module("modren", b"5 REM\r7PRINT\r7 GOTO 5\r")
    check(
        st == 0x02 and out == b"10 REM\r20PRINT\r20 GOTO 10\r",
        "renumber: a line without a space after its number still maps",
    )


def test_renumber_overtake_guard():
    lines = b"".join(b"%d GOTO %d\r" % (i, i) for i in range(1, 400))
    pre, post = lines[: len(lines) // 2], lines[len(lines) // 2 :]
    end = BUF + len(lines) + 40  # numbers grow by far more than 40 bytes
    st, _, mem = run_module("modren", pre, post, buf_end=end)
    gs, ge = BUF + len(pre), end - len(post)
    intact = bytes(mem[BUF:gs]) == pre and bytes(mem[ge:end]) == post
    check(st == 0x01 and intact, "renumber: overtake refused, buffer unchanged")
    st, out, _ = run_module("modren", pre, post)
    expected = b"".join(b"%d GOTO %d\r" % (i * 10, i * 10) for i in range(1, 400))
    check(st == 0x02 and out == expected, "renumber: 399 lines with room to grow")


KEY_RETURN = 0x0D
KEY_F1 = 0x85  # toggle case sensitivity
KEY_CRSR_DN = 0x11  # FIND -> REPLACE field
KEY_DEL = 0x14


def run_sfr(doc, keys, cursor=0, buf_end=BUF_END):
    """Run MODSFR on `doc` with scripted keys; STOP is sent once they run out.

    The editor's gap (its cursor, where the search starts) is at `cursor`.

    Returns (status, text, cursor offset, edited flag, status-bar text):
    the text is the buffer read across the module's final gap, the cursor
    offset is where that gap starts (the match the editor will show).
    """
    pre, post = doc[:cursor], doc[cursor:]
    st, _, mem = run_module("modsfr", pre, post, buf_end=buf_end, keys=keys)
    gs = mem[0x0216] | (mem[0x0217] << 8)
    ge = mem[0x0218] | (mem[0x0219] << 8)
    text = bytes(mem[BUF:gs]) + bytes(mem[ge:buf_end])
    bar = "".join(
        chr(c + 0x40) if 1 <= c <= 26 else chr(c) for c in mem[0x0400:0x040B]
    ).rstrip()
    return st, text, gs - BUF, mem[0x021F], bar


def test_search_replace():
    doc = b'10 PRINT"hello"\r20 PRINT HELLO:REM hello\r'
    st, text, cur, ed, bar = run_sfr(doc, b"HELLO\r")
    check(
        (st, text, cur, ed, bar) == (0x04, doc, 9, 0, "FOUND"),
        "sfr: case-insensitive find moves the cursor to the first match",
    )
    st, _, cur, _, _ = run_sfr(doc, b"HELLO\r\r\r")
    check(st == 0x04 and cur == 35, "sfr: RETURN in FIND steps to later matches")
    st, _, cur, _, bar = run_sfr(doc, b"HELLO\r\r\r\r")
    check(cur == 35 and bar == "NOT FOUND", "sfr: past the last match")
    st, _, cur, _, _ = run_sfr(doc, bytes([KEY_F1]) + b"HELLO\r")
    check(st == 0x04 and cur == 25, "sfr: F1 makes the search case-sensitive")
    st, text, cur, ed, bar = run_sfr(doc, b"XHELLO\r")
    check(
        (st, text, ed, bar) == (0x00, doc, 0, "NOT FOUND"),
        "sfr: no match leaves the buffer and cursor alone",
    )
    # shifted letters ($C1-$DA, how the editor stores SHIFT+letter) fold too
    st, _, cur, _, _ = run_sfr(b"10 REM \xc8\xc5\xcc\xcc\xcf\r", b"hello\r")
    check(st == 0x04 and cur == 7, "sfr: case-insensitive find matches shifted text")
    st, _, _, _, bar = run_sfr(b"AB", b"ABC\r")
    check(st == 0x00 and bar == "NOT FOUND", "sfr: pattern longer than text")

    st, _, cur, _, _ = run_sfr(b"XXAB", b"AB\r")
    check(st == 0x04 and cur == 2, "sfr: match ending at the last byte")
    st, _, cur, _, _ = run_sfr(doc, b"HELLO\r", cursor=10)
    check(st == 0x04 and cur == 25, "sfr: the search starts at the cursor")
    st, _, cur, _, bar = run_sfr(doc, b"PRINT\r", cursor=doc.index(b"20") + 4)
    check(st == 0x00 and bar == "NOT FOUND", "sfr: nothing before the cursor")

    keys = b"HELLO\r" + bytes([KEY_CRSR_DN]) + b"BYE\r"
    st, text, _, ed, _ = run_sfr(doc, keys)
    check(
        st == 0x04 and ed and text == doc.replace(b"hello", b"BYE", 1),
        "sfr: RETURN in REPLACE replaces the current match",
    )
    keys = b"HELLO\r" + bytes([KEY_CRSR_DN]) + b"\r\r\r"
    st, text, _, ed, _ = run_sfr(doc, keys)
    check(
        st == 0x04 and ed and text == b'10 PRINT""\r20 PRINT :REM \r',
        "sfr: empty replacement deletes each match in turn",
    )
    keys = b"HELLX" + bytes([KEY_DEL]) + b"O\r" + bytes([KEY_CRSR_DN]) + b"HI\r"
    st, text, _, _, bar = run_sfr(doc, keys, buf_end=BUF + len(doc) + 1)
    check(
        st == 0x04 and text == doc and bar == "BUFFER FULL",
        "sfr: replace refused when the gap is too small",
    )


DIS_NOTICE = b"; *** DISASSEMBLY TRUNCATED ***\r"


def test_disassemble_short_tail():
    # A PRG ending in a lone JSR opcode: its operand bytes would lie past
    # the end of the binary, where the output text starts.
    st, out, _ = run_module("moddis", bytes([0x01, 0x08, 0xA9, 0x41, 0x20]))
    lines = out.split(b"\r")
    check(
        st == 0x02
        and lines[0] == b".ORG $0801"
        and lines[1].startswith(b"    LDA #$41    ;0801:A9 41")
        and lines[2].startswith(b"    .BYTE $20   ;0803:20 ")
        and len(lines[1]) == len(lines[2])
        and lines[3:] == [b""],
        "dis: lone final $20 shown as .BYTE $20, not JSR",
    )
    # LDA abs with one operand byte left: both leftovers become .BYTE
    st, out, _ = run_module("moddis", bytes([0x00, 0xC0, 0xEA, 0xAD, 0x34]))
    lines = out.split(b"\r")
    check(
        st == 0x02
        and lines[1].startswith(b"    NOP         ;C000:EA")
        and lines[2].startswith(b"    .BYTE $AD   ;C001:AD ")
        and lines[3].startswith(b"    .BYTE $34   ;C002:34 ")
        and lines[4:] == [b""],
        "dis: every byte of a cut-short instruction shown as .BYTE",
    )


def test_disassemble_truncates_at_line():
    # 4 K of code makes ~150 K of text; the 24 K buffer holds a few hundred
    # lines, so the listing must stop on a whole line and say so.
    body = bytes([0xAD, 0x34, 0x12, 0xEA] * 1024)
    pre = bytes([0x00, 0x10]) + body
    st, out, mem = run_module("moddis", pre)
    new_end = mem[0x021F] | (mem[0x0220] << 8)
    lines = out.split(b"\r")[:-1]
    check(
        st == 0x02
        and out.endswith(DIS_NOTICE)
        and out.count(DIS_NOTICE) == 1
        and new_end < BUF_END
        and len(lines) > 100
        and all(len(x) == 36 for x in lines[1:-1]),
        "dis: oversized listing ends on a whole line with the truncation notice",
    )
    # the notice is a comment line, so the partial listing still assembles
    check(lines[-1].startswith(b";"), "dis: truncation notice is a ';' comment")
    # an end that isn't page-aligned: no bytes lost before it, one byte free
    for end in (BUF_END - 0x41, BUF_END - 0xC3):
        st, out, mem = run_module("moddis", pre, buf_end=end)
        new_end = mem[0x021F] | (mem[0x0220] << 8)
        room = end - BUF - len(pre)
        assert st == 0x02 and out.endswith(DIS_NOTICE) and new_end < end
        assert len(out) + 37 >= room, f"stopped early: {len(out)} of {room}"
    print("ok: dis: unaligned buffer ends used to the last whole line")


def end_script(home, col, row, keys):
    """Run MODSCRH's end-of-script handler (its IMAIN entry at $C00A) with
    the screen's top left cell and the cursor as given, until it re-enters
    the IDE at $080D. Returns (what it printed, keys left unread). The REU
    fetch that restores the IDE is a plain memory write here."""
    prg = (BUILD / "modscrh.prg").read_bytes()
    load = prg[0] | (prg[1] << 8)
    assert load == 0xC000
    m = MPU()
    mem = m.memory
    mem[load : load + len(prg) - 2] = list(prg[2:])
    for a in range(0xE000, 0x10000):
        mem[a] = 0x60  # every Kernal entry is an RTS
    mem[0x0400], mem[0xD3], mem[0xD6] = home, col, row
    out, keys = bytearray(), list(keys)
    m.sp, m.pc = 0xFF, 0xC00A
    for _ in range(200_000):
        if m.pc == 0x080D:
            return bytes(out), keys
        if m.pc == CHROUT:
            out.append(m.a)
        elif m.pc == GETIN:
            assert keys, "the handler is waiting for a key that never comes"
            m.a = keys.pop(0)
            m.p &= ~(m.ZERO | m.NEGATIVE)
            m.p |= (m.ZERO if m.a == 0 else 0) | (m.a & m.NEGATIVE)
            ret = m.stPop() | (m.stPop() << 8)
            m.pc = ret + 1
            continue
        m.step()
    raise AssertionError(f"modscrh: runaway at ${m.pc:04x}")


def test_script_end_holds_output():
    blank, letter = 0x20, 0x08
    # nothing printed: READY. alone (cursor on row 2), or an error (row 0)
    for row in (2, 0):
        out, keys = end_script(blank, 0, row, [0x41])
        assert out == b"" and keys == [0x41], (row, out, keys)
    print("ok: a script that printed nothing returns to the IDE at once")
    # output on screen: a key typed during the run is dropped, the next one
    # pressed ends the wait
    out, keys = end_script(letter, 0, 5, [0x41, 0, 0, 0, 0x20, 0x42])
    check(
        out == b"PRESS ANY KEY" and keys == [0x42],
        "a script that printed something waits for a key before the IDE returns",
    )
    out, keys = end_script(blank, 0, 3, [0, 0x20])  # a blank line, then READY.
    assert out == b"PRESS ANY KEY" and keys == []
    out, keys = end_script(letter, 7, 1, [0, 0x20])  # stopped in mid-line
    check(out == b"\rPRESS ANY KEY", "in mid-line the message starts a new line")


def main():
    for name in ("modtok", "moddet", "modren", "modsfr", "modsct", "moddis", "modscrh"):
        if not (BUILD / f"{name}.prg").exists():
            sys.exit(f"build/{name}.prg not found — run: bash make_petproject.sh")
    test_tokenize_round_trip()
    test_tokenize_from_both_sides_of_the_gap()
    test_tokenize_checks_before_writing()
    test_tokenize_long_lines()
    test_tokenize_large_program()
    test_every_keyword()
    test_extended_keywords_only_as_statements()
    test_shifted_abbreviations()
    test_tokenize_page_boundaries()
    test_script_then_extended_keyword()
    test_renumber()
    test_renumber_duplicates()
    test_renumber_overtake_guard()
    test_search_replace()
    test_disassemble_short_tail()
    test_disassemble_truncates_at_line()
    test_script_end_holds_output()
    print("\nall module tests passed")


if __name__ == "__main__":
    main()
