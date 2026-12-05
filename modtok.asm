; ============================================================================
; modtok.asm — Tokenizer module for PETProject
;
; Converts plain-text BASIC (CR-separated lines) to a tokenized BASIC 2.0
; PRG and writes it straight to the file the editor has open. The text in
; the buffer is only read: it is never moved or changed, so there is
; nothing to put back afterwards and no size at which a listing stops
; being saveable. Inverse of moddet.asm, which the editor runs on load.
;
; Entry:  JSR MOD_LO_BASE (first 3 bytes = JMP tokenize)
;
; Input:  the text as two runs, either side of the editor's gap:
;           [MOD_BUF, MOD_GAP_START) and [MOD_GAP_END, MOD_BUF_END)
;         Each run must end at the end of a line. The editor moves the gap
;         to a line start before the call, and puts a CR in the byte after
;         the last run in case the final line has none. Nothing here reads
;         past a CR, so that one byte is all the end of the text needs.
;
; MOD_COMMAND selects the job; the editor calls both, in this order:
;
;   0  check   Nothing is written. Answers one question: will the listing
;              MODDET makes of this program on load fit the buffer? ('?'
;              comes back as PRINT, an abbreviation as the whole keyword,
;              a line number gains its space.)
;              MOD_STATUS = $00 yes, $03 no (too large to load again).
;              A quick upper bound settles it for anything not close to
;              the limit; only then is the program tokenized as a dry run
;              to get the exact answer (rt_add / rt_fits).
;
;   1  write   Tokenize to the current output channel (the editor has done
;              OPEN and CHKOUT) with CHROUT.
;              MOD_STATUS = $00 written, $06 write error (ST in
;              MOD_NEW_END_LO).
;              A line is tokenized into a 256-byte buffer first, because
;              its link word (the address of the next line) comes before
;              it in the file and is only known once the line is done. A
;              line that outgrows the buffer is tokenized a second time
;              straight to the file, its link now being known.
;
; Tokenization:
;   Longest keyword match wins. No tokenization inside "" strings.
;   After REM: rest of line is literal. Operators tokenized outside strings.
;
; ZP dual-use (no overlap — LINENO only used before try_keyword is called).
; Addresses come from zp.inc:
;   ZP_SCRATCH+0/+1 = LINENO lo/hi  (digit parse phase)
;                   = KW_TOKEN / KW_XSAVE  (try_keyword phase)
;   ZP_SCRATCH+2/+3 = TMP16 lo/hi   (multiply scratch / kwtab pointer)
;   ZP_SCRATCH+4    = IN_STRING      ($FF = inside string, $00 = not)
;   ZP_SCRATCH+5    = AFTER_REM      ($FF = past REM, $00 = not)
;   ZP_PTR1         = BASIC_ADDR     (running $0801-based C64 address)
;   ZP_PTR2         = SRC_PTR        (input pointer)
;   ZP_PTR3         = DST_PTR        (check: MOD_BUF + bytes the PRG would have)
;
; Lessons from moddet: PHA/PLA around JSR before branches. INC corrupts flags.
; Advance SRC_PTR past CR before re-entering @line_loop.
; ============================================================================

.setcpu "6502"

CHROUT          = $FFD2
READST          = $FFB7

MOD_MAGIC       = $0212
MOD_MAGIC_VAL   = $4D
MOD_COMMAND     = $0213
MOD_BUF_LO      = $0214
MOD_BUF_HI      = $0215
MOD_GAP_START_LO = $0216
MOD_GAP_START_HI = $0217
MOD_GAP_END_LO  = $0218
MOD_GAP_END_HI  = $0219
MOD_BUF_END_LO  = $021A
MOD_BUF_END_HI  = $021B
MOD_STATUS      = $021E
MOD_NEW_END_LO  = $021F

TOK_CMD_CHECK   = 0
TOK_CMD_WRITE   = 1
TOK_OK          = $00
TOK_TOO_LARGE   = $03           ; check: the listing would not load again
TOK_WRITE_ERR   = $06           ; write: ST was not 0 after a line

; ---- ZP scratch — addresses come from zp.inc (see docs/c128-port-notes.md) --
.include "zp.inc"
.include "kwtab.inc"

LINENO          = ZP_SCRATCH+0  ; line number lo (hi at +1); also KW_TOKEN
KW_TOKEN        = ZP_SCRATCH+0  ; token byte (try_keyword) — same ZP, different phase
KW_XSAVE        = ZP_SCRATCH+1  ; saved source index (try_keyword)
TMP16           = ZP_SCRATCH+2  ; 16-bit scratch lo (hi at +3)
IN_STRING       = ZP_SCRATCH+4
AFTER_REM       = ZP_SCRATCH+5
BASIC_ADDR      = ZP_PTR1       ; lo (hi at +1)
SRC_PTR         = ZP_PTR2       ; lo (hi at +1)
DST_PTR         = ZP_PTR3       ; lo (hi at +1)

BASIC_START     = $0801

; PRG load address comes from the linker config (MAIN start) and must
; agree with layout.inc, which the module loader in modules.asm uses.
.import __MAIN_START__
.include "layout.inc"
.assert __MAIN_START__ = MOD_LO_BASE, lderror, "modtok: linker config load address disagrees with layout.inc MOD_LO_BASE"
.segment "LOADADDR"
    .word __MAIN_START__

.segment "CODE"

    jmp tokenize

; ============================================================================
; tokenize
; ============================================================================

tokenize:
    lda MOD_MAGIC
    cmp #MOD_MAGIC_VAL
    beq :+
    lda #$01
    sta MOD_STATUS
    rts
:
    lda #0
    sta io_err
    sta direct
    ldx MOD_COMMAND
    bne @write

    ; ---- Check: will MODDET's listing of this program fit the buffer? ----
    jsr scan_bound              ; C=0: yes, by a margin
    bcc @ok
    lda #$FF
    sta dry
    jsr tok_pass                ; the exact answer: a dry run
    jsr rt_fits
    bcs @ok
    lda #TOK_TOO_LARGE
    bne @status                 ; (always)

    ; ---- Write ----
@write:
    sta dry                     ; A = 0
    jsr tok_pass
    lda io_err
    beq @ok
    sta MOD_NEW_END_LO          ; the ST value
    lda #TOK_WRITE_ERR
    bne @status                 ; (always)
@ok:
    lda #TOK_OK
@status:
    sta MOD_STATUS
    rts

; ============================================================================
; scan_bound — upper bound on how much longer than the text MODDET's
; listing can be, compared with the free space.
;
; Listing minus text is at most 4 for each '?' (PRINT), 6 for each shifted
; letter (it ends an abbreviation; "aS" is ASSEMBLE) and 2 for each line (a
; missing line number comes back as "0 "). MODDET also needs room for the
; listing to run ahead of the tokens it is still reading, by up to 2 a
; line (a one-digit line number is shorter than its 4-byte header). So:
; 4 per '?', 4 per CR, 6 per shifted letter, and 16 over.
;
; C=0 if that fits in the gap (the free space); C=1 if not, or not known.
; Clobbers A, X, Y, TMP16, SRC_PTR.
; ============================================================================

.macro scan_one
    .local four, add, skip
    buf_lda SRC_PTR
    cmp #$0D
    beq four
    cmp #'?'
    beq four
    cmp #$C1
    bcc skip
    cmp #$DB
    bcs skip
    lda #6
    bne add                     ; (always)
four:
    lda #4
add:
    clc
    adc bound
    sta bound
    bcc skip
    inc bound+1
    bne skip
    dec bound_ovf               ; past 65535
skip:
.endmacro

scan_bound:
    lda #0
    sta bound
    sta bound+1
    sta bound_ovf
    jsr seg_first
sb_seg:
    ; TMP16 = bytes in the partial last page, X = whole pages
    sec
    lda seg_end
    sbc SRC_PTR
    sta TMP16
    lda seg_end+1
    sbc SRC_PTR+1
    bcc sb_next_seg               ; (an empty or inverted run)
    tax
    ldy #0
    txa
    beq sb_tail
sb_page:
    scan_one
    iny
    bne sb_page
    inc SRC_PTR+1
    dex
    bne sb_page
sb_tail:
    cpy TMP16
    beq sb_next_seg
    scan_one
    iny
    bne sb_tail                   ; (always: Y < TMP16 <= 255)
sb_next_seg:
    jsr seg_next
    bcc sb_seg

    lda bound_ovf
    bne sb_no
    ; bound + 16 <= MOD_GAP_END - MOD_GAP_START ?
    clc
    lda bound
    adc #16
    sta bound
    bcc :+
    inc bound+1
    beq sb_no
:   sec
    lda MOD_GAP_END_LO
    sbc MOD_GAP_START_LO
    sta TMP16
    lda MOD_GAP_END_HI
    sbc MOD_GAP_START_HI
    sta TMP16+1
    lda TMP16
    cmp bound
    lda TMP16+1
    sbc bound+1                 ; C=1 if gap >= bound
    bcc sb_no
    clc
    rts
sb_no:
    sec
    rts

; ============================================================================
; seg_first / seg_next — step SRC_PTR through the two runs of text.
; seg_next: C=0 and SRC_PTR at the start of the second run, or C=1 if the
; second run is already the current one.
; ============================================================================

seg_first:
    lda MOD_BUF_LO
    sta SRC_PTR
    lda MOD_BUF_HI
    sta SRC_PTR+1
    lda MOD_GAP_START_LO
    sta seg_end
    lda MOD_GAP_START_HI
    sta seg_end+1
    lda #0
    sta seg_idx
    rts

seg_next:
    lda seg_idx
    bne @none
    inc seg_idx
    lda MOD_GAP_END_LO
    sta SRC_PTR
    lda MOD_GAP_END_HI
    sta SRC_PTR+1
    lda MOD_BUF_END_LO
    sta seg_end
    lda MOD_BUF_END_HI
    sta seg_end+1
    clc
    rts
@none:
    sec
    rts

; ============================================================================
; tok_pass — one walk over the source: a dry run (dry = $FF: the bytes are
; counted in DST_PTR and rt_max tracks the round trip, see rt_add) or the
; real thing (dry = 0: the bytes go to the file).
; ============================================================================

tok_pass:
    jsr seg_first
    lda MOD_BUF_LO
    sta DST_PTR
    lda MOD_BUF_HI
    sta DST_PTR+1
    lda #0
    sta rt_d
    sta rt_d+1
    sta rt_max
    sta rt_max+1

    lda #<BASIC_START
    jsr emit_raw
    lda #>BASIC_START
    jsr emit_raw                ; PRG load-address header: $0801 lo, hi

    lda #<BASIC_START
    sta BASIC_ADDR
    lda #>BASIC_START
    sta BASIC_ADDR+1

; ============================================================================
; @line_loop
; ============================================================================

@line_loop:
    ; A write error: stop here; the caller reports it.
    lda io_err
    beq :+
    rts
:
    ; End of this run of text? (>= rather than =: an unterminated last
    ; line ends on the CR the editor put after the run.)
    lda SRC_PTR
    cmp seg_end
    lda SRC_PTR+1
    sbc seg_end+1
    bcc @in_run
    jsr seg_next
    bcc @line_loop
    jmp @all_done
@in_run:

    ldy #0
    buf_lda SRC_PTR
    bne :+
    jmp @all_done
:   cmp #$0D
    bne @new_line
    jsr inc_src_ptr
    jmp @line_loop

@new_line:
    ; Where this line starts, in case it has to be done twice (line_done).
    lda SRC_PTR
    sta line_src
    lda SRC_PTR+1
    sta line_src+1
    lda BASIC_ADDR
    sta line_addr
    lda BASIC_ADDR+1
    sta line_addr+1
    lda #0
    sta out_len
    sta too_long

@parse_lineno:
    lda #0
    sta LINENO
    sta LINENO+1

@digit_loop:
    ldy #0
    buf_lda SRC_PTR
    cmp #'0'
    bcc @digits_done
    cmp #'9'+1
    bcs @digits_done
    sec
    sbc #'0'
    pha                         ; save digit; mul uses shifts
    ; TMP16 = LINENO<<1
    lda LINENO
    asl a
    sta TMP16
    lda LINENO+1
    rol a
    sta TMP16+1
    ; LINENO <<= 3
    asl LINENO
    rol LINENO+1
    asl LINENO
    rol LINENO+1
    asl LINENO
    rol LINENO+1
    ; LINENO = *8 + *2 = *10
    lda LINENO
    clc
    adc TMP16
    sta LINENO
    lda LINENO+1
    adc TMP16+1
    sta LINENO+1
    pla                         ; retrieve digit
    clc
    adc LINENO
    sta LINENO
    bcc :+
    inc LINENO+1
:   jsr inc_src_ptr
    jmp @digit_loop

@digits_done:
@skip_spaces:
    ldy #0
    buf_lda SRC_PTR
    cmp #$20
    bne @begin_line
    jsr inc_src_ptr
    jmp @skip_spaces

@begin_line:
    ; The link word: a placeholder in the line buffer, filled in when the
    ; line is done. When the line is being redone straight to the file,
    ; the link has already been written.
    bit direct
    bmi :+
    lda #0
    jsr emit_byte               ; link word placeholder lo
    jsr emit_byte               ; link word placeholder hi
:   lda LINENO
    jsr emit_byte               ; line number lo
    lda LINENO+1
    jsr emit_byte               ; line number hi

    lda BASIC_ADDR
    clc
    adc #4
    sta BASIC_ADDR
    bcc :+
    inc BASIC_ADDR+1
:
    ; Round trip: MODDET reads these 4 bytes and writes the line number
    ; in decimal plus one space.
    ldx #4                      ; index into rt_pow10: 10000, 1000, 100, 10
@rt_digits:
    lda LINENO
    cmp rt_pow10_lo-1,x
    lda LINENO+1
    sbc rt_pow10_hi-1,x
    bcs @rt_have                ; LINENO >= this power: X+1 digits
    dex
    bne @rt_digits
@rt_have:
    txa                         ; digits - 1 (0..4)
    sec
    sbc #2                      ; (digits + 1 space) - 4 bytes read
    jsr rt_add

    lda #0
    sta IN_STRING
    sta AFTER_REM
    sta after_data
    lda #$FF
    sta at_stmt                 ; a line starts with a statement

; ============================================================================
; @token_loop
; ============================================================================

@token_loop:
    ldy #0
    buf_lda SRC_PTR
    bne :+
    jmp @eof_line               ; source ended mid-line — close the line first
:   cmp #$0D
    bne :+                      ; @end_line is out of branch range
    jmp @end_line
:

    lda AFTER_REM
    beq :+
    jmp @literal
:
    ldy #0
    buf_lda SRC_PTR
    cmp #$22
    bne @no_quote
    lda IN_STRING
    eor #$FF
    sta IN_STRING
    lda #0
    sta at_stmt
    lda #$22
    jsr inc_src_ptr
    jsr emit_byte
    jsr inc_basic_addr
    jmp @token_loop
@no_quote:

    lda IN_STRING
    bne @literal

    ; DATA statements: real CRUNCH copies everything after DATA literally
    ; until ':' (outside quotes) or end of line.  Tokenizing here corrupts
    ; the data — "DATA MONDAY" LISTs fine but READs garbage token bytes.
    lda after_data
    beq @not_data
    ldy #0
    buf_lda SRC_PTR
    cmp #':'
    bne @literal                ; still inside the DATA item list
    lda #0
    sta after_data              ; ':' ends the statement...
    jmp @literal                ; ...and is itself emitted literally
@not_data:

    ; '?' is BASIC shorthand for PRINT — CRUNCH tokenizes it to $99.
    ; Left literal it would be a runtime SYNTAX ERROR.
    ldy #0
    buf_lda SRC_PTR
    cmp #'?'
    bne @not_qmark
    jsr inc_src_ptr
    lda #0
    sta at_stmt
    lda #$99                    ; PRINT token
    jsr emit_byte
    jsr inc_basic_addr
    lda #4                      ; round trip: 1 token byte -> "PRINT"
    jsr rt_add
    jmp @token_loop
@not_qmark:

    jsr try_keyword
    bcc @literal

    ; keyword matched: A = token, SRC_PTR advanced
    cmp #$8F                    ; REM — rest of LINE is literal
    bne :+
    ldx #$FF
    stx AFTER_REM
:   cmp #$83                    ; DATA — rest of STATEMENT is literal
    bne :+
    ldx #$FF
    stx after_data
:   ldx #0                      ; a statement follows THEN, nothing else
    cmp #$A7
    bne :+
    dex
:   stx at_stmt
    jsr emit_byte
    jsr inc_basic_addr
    ldx kw_full                 ; round trip: 1 token byte -> the whole
    dex                         ; keyword, even when it was abbreviated
    beq :+
    txa
    jsr rt_add
:   jmp @token_loop

@literal:
    ldy #0
    buf_lda SRC_PTR
    ldx at_stmt
    cmp #' '
    beq @lit_emit               ; spaces don't change it
    ldx #0
    cmp #':'
    bne @lit_emit
    bit IN_STRING
    bmi @lit_emit               ; a ':' inside a string
    dex                         ; X = $FF: a statement starts after ':'
@lit_emit:
    stx at_stmt
    jsr inc_src_ptr
    jsr emit_byte
    jsr inc_basic_addr
    jmp @token_loop

@end_line:
    jsr inc_src_ptr             ; advance past CR first (moddet lesson)
    lda #0
    jsr emit_byte               ; null terminator
    jsr inc_basic_addr

    jsr line_done               ; C=1: do the line again, straight to the file
    bcs @redo
    jmp @line_loop

@eof_line:
    ; A NUL in the text ends the program: close the line properly — emit
    ; the $00 terminator and its link word — before finishing. Otherwise
    ; the line's link stays $0000, which is BASIC's end-of-program marker,
    ; and the whole line silently vanishes.
    lda #0
    jsr emit_byte
    jsr inc_basic_addr
    jsr line_done
    bcc @all_done
@redo:
    jmp @parse_lineno

; ============================================================================
; @all_done
; ============================================================================

@all_done:
    lda #0
    jsr emit_raw
    lda #0
    jmp emit_raw                ; $00 $00 end-of-program (tail call)

; ============================================================================
; line_done — the line in the buffer is complete (terminator included, and
; BASIC_ADDR is the address of the next line): write it out.
;
; C=0 done. C=1: the line did not fit the buffer; its link word has been
; written, SRC_PTR and BASIC_ADDR are back at the start of the line and
; direct is set — the caller tokenizes it again from @parse_lineno, and
; this time every byte goes straight to the file.
; ============================================================================

line_done:
    bit dry
    bmi @ok                     ; dry run: nothing to write
    bit direct
    bmi @was_direct
    lda too_long
    bne @again
    ; Fill in the link word and send the line.
    lda BASIC_ADDR
    sta line_out
    lda BASIC_ADDR+1
    sta line_out+1
    ldx #0
@send:
    stx out_x
    lda line_out,x
    jsr CHROUT
    ldx out_x
    inx
    cpx out_len
    bne @send
    beq @check                  ; (always)

@again:
    lda BASIC_ADDR
    jsr CHROUT
    lda BASIC_ADDR+1
    jsr CHROUT
    lda line_src
    sta SRC_PTR
    lda line_src+1
    sta SRC_PTR+1
    lda line_addr
    sta BASIC_ADDR
    lda line_addr+1
    sta BASIC_ADDR+1
    lda #$FF
    sta direct
    sec
    rts

@was_direct:
    lda #0
    sta direct
@check:
    jsr READST
    sta io_err                  ; 0 = fine
@ok:
    clc
    rts

; ============================================================================
; try_keyword — longest-first keyword match at SRC_PTR.
;
; Table: [token][chars, last|$80] ... $FF sentinel (kwtab.inc), searched
; through its first-letter index.
;
; Register protocol:
;   TMP16 (ZP_SCRATCH+2/+3): address of the entry being compared.
;   KW_TOKEN (ZP_SCRATCH+0): token byte of that entry.
;   X: position in kw_idx_lo/hi.  Y: index into the entry (source index Y-1).
;
; Returns carry set + A=token on match (SRC_PTR advanced by keyword length).
;         carry clear on no match.
; ============================================================================

try_keyword:
    ; ---- Fast paths (the bulk of the old cost was here) ----
    ; The old loop walked the whole ~600-byte table with a 16-bit INC and
    ; a PHA/PLA flag dance per BYTE, for every source character — saving
    ; a large file took minutes.  Three fixes, ~10x combined:
    ;   1. single-char operators dispatch through an 8-entry table,
    ;   2. characters that can't start a keyword skip the scan entirely,
    ;   3. entries reject on their first char, and the walk is Y-indexed
    ;      from a pointer that only advances once per entry.
    ; Since then: a first-letter index replaces the first-char rejects.
    ldy #0
    buf_lda SRC_PTR
    ldx #7
@op_chk:
    cmp kw_op_chars,x
    beq @op_hit
    dex
    bpl @op_chk
    ; Only A-Z can start a multi-char keyword — digits, space, and
    ; punctuation can never match, so don't scan at all.
    cmp #'A'
    bcc @kw_no_match
    cmp #'Z'+1
    bcs @kw_no_match

    ; ---- First-letter index (kwtab.inc) ----
    ; Walking the whole table rejected ~85 entries on their first char
    ; for every letter in the source.  The index lists, in table order,
    ; just the entries that start with this letter; every entry in
    ; between would have failed the first-char reject, so trying only
    ; these is the same longest-first search.
    tax
    lda kw_first-'A',x
    tax
@kw_cand:
    lda kw_idx_hi,x
    beq @kw_no_match            ; end of this letter's list
    sta TMP16+1
    lda kw_idx_lo,x
    sta TMP16
    ldy #0
    lda (TMP16),y
    sta KW_TOKEN
    ; The first char is known equal (and never an entry's final char —
    ; kwtab.inc asserts it), so the compare starts at the second.
    ldy #2
@kw_cmp:
    dey
    buf_lda SRC_PTR             ; source char at (kw index - 1)
    iny
    eor (TMP16),y               ; $00 = match; $80 = match on final char
    asl                         ; C = final-char flag, A = difference << 1
    bne @kw_cand_next           ; real difference → next candidate
    bcs @kw_hit                 ; matched the entry's final char
    ; Exact match. If that was the entry's final char (bit 7 set), the
    ; source has a SHIFTED letter equal to it — "T<shift-O>" against TO.
    ; That is not this keyword (a shifted letter only ends an abbreviation
    ; before the final char), so try the next candidate. The old code
    ; compared on into the following table bytes instead, off entry
    ; boundaries, and could run past the $FF sentinel into whatever
    ; memory followed the module — on a common abbreviation habit.
    lda (TMP16),y
    bmi @kw_cand_next
    iny
    bne @kw_cmp                 ; always taken (Y stays tiny)
@kw_cand_next:
    inx
    bne @kw_cand                ; always taken (X < 256)
@kw_no_match:
    clc
    rts

@kw_hit:
    ; PETProject's own keywords ($CC-$D8) are statements the script runner
    ; dispatches only at the start of a statement. Anywhere else, or as an
    ; assignment target, the same letters are an ordinary variable name, as
    ; on a stock C64: PRINT STATUS, DRIVE=8 and A=COPY+1 must not become
    ; tokens a C64 can't run. (DRIVE 9 or RUNPROG "X" still tokenize.)
    lda KW_TOKEN
    cmp #$CC
    bcc @kw_full_match          ; a BASIC 2.0 keyword: always
    lda at_stmt
    beq @kw_cand_next
    sty kw_len
@kw_peek:                       ; next non-space source char after it
    buf_lda SRC_PTR
    iny
    cmp #' '
    beq @kw_peek
    ldy kw_len
    cmp #'='
    beq @kw_cand_next
    bne @kw_full_match          ; always

@op_hit:
    lda #1
    sta kw_full                 ; an operator is one char either way
    lda kw_op_tokens,x
    sta KW_TOKEN
    jsr inc_src_ptr             ; consume the operator char
    lda KW_TOKEN
    sec
    rts

@kw_full_match:
    ; Keyword chars occupy offsets 1..Y, so Y = keyword length (1..255,
    ; never 0): advance SRC_PTR past them in one add.
    ; kw_full = the keyword's whole length — more than Y when the source
    ; abbreviated it — found by walking on to the entry's bit-7 final char.
    sty kw_len
:   lda (TMP16),y
    bmi :+
    iny
    bne :-
:   sty kw_full
    lda kw_len
    clc
    adc SRC_PTR
    sta SRC_PTR
    bcc :+
    inc SRC_PTR+1
:   lda KW_TOKEN
    sec
    rts

; Single-char operator dispatch — chars and their BASIC tokens (same
; encodings as the kwtab's 1-char entries, which are never matched as
; entries).
kw_op_chars:  .byte $2A,$2B,$2D,$2F,$3C,$3D,$3E,$5E   ; * + - / < = > ^
kw_op_tokens: .byte $AC,$AA,$AB,$AD,$B3,$B2,$B1,$AE


; ============================================================================
; inc_basic_addr — advance BASIC_ADDR by 1.
; ============================================================================

inc_basic_addr:
    inc BASIC_ADDR
    bne :+
    inc BASIC_ADDR+1
:   rts

; ============================================================================
; emit_byte — one byte of the current line. Preserves A and X.
;   dry run:   counted (DST_PTR)
;   write:     into line_out; past 256 bytes the line is flagged too_long
;              and only counted on (line_done redoes it)
;   direct:    straight to the file (the redo)
; emit_raw — a byte outside any line: the PRG header and the end marker.
; ============================================================================

emit_byte:
    bit dry
    bmi emit_count
    bit direct
    bmi emit_out
    ldy out_len
    sta line_out,y
    inc out_len
    bne :+
    dec too_long                ; 256 bytes and counting
:   rts

emit_raw:
    bit dry
    bmi emit_count
emit_out:
    pha
    stx out_x
    jsr CHROUT
    ldx out_x
    pla
    rts

emit_count:
    inc DST_PTR
    bne :+
    inc DST_PTR+1
:   rts

; ============================================================================
; rt_add — round-trip bookkeeping.  After the save the editor runs MODDET
; over this output to get the text back; MODDET is a stream too (listing
; written from the bottom, tokens read from a copy at the top), and it
; fails if the listing ever catches up with the unread tokens.  rt_d is
; (listing bytes MODDET has written) - (token bytes it has read) at this
; point of the program; it only moves at a line header and at a keyword
; token, where A = the signed change.  rt_max is its high-water mark.
; Clobbers A, Y.
; ============================================================================

rt_add:
    ldy #0
    cmp #$80
    bcc :+
    dey                         ; sign-extend a negative change
:   clc
    adc rt_d
    sta rt_d
    tya
    adc rt_d+1
    sta rt_d+1
    lda rt_max                  ; signed 16-bit: rt_max >= rt_d ?
    cmp rt_d
    lda rt_max+1
    sbc rt_d+1
    bvc :+
    eor #$80
:   bpl @keep
    lda rt_d
    sta rt_max
    lda rt_d+1
    sta rt_max+1
@keep:
    rts

; ============================================================================
; rt_fits — C=1 if MODDET can turn this output back into text in the same
; buffer: high-water mark + output size <= buffer size (2 bytes stricter
; than MODDET's own check).  Checked as rt_max + DST_PTR <= MOD_BUF_END.
; Clobbers A, TMP16.
; ============================================================================

rt_fits:
    lda rt_max
    clc
    adc DST_PTR
    sta TMP16
    lda rt_max+1
    adc DST_PTR+1
    bcs @no                     ; past $FFFF: certainly not
    sta TMP16+1
    lda MOD_BUF_END_LO
    cmp TMP16
    lda MOD_BUF_END_HI
    sbc TMP16+1                 ; C=1 if MOD_BUF_END >= the sum
    rts
@no:
    clc
    rts

rt_pow10_lo: .lobytes 10, 100, 1000, 10000
rt_pow10_hi: .hibytes 10, 100, 1000, 10000


; ============================================================================
; inc_src_ptr — advance SRC_PTR by 1.
; ============================================================================

inc_src_ptr:
    inc SRC_PTR
    bne :+
    inc SRC_PTR+1
:   rts

; after_data — $FF while inside a DATA statement (module RAM; ZP is full)
after_data:
    .byte 0

; at_stmt — $FF where a statement may start (line start, after an unquoted
; ':' or THEN, spaces aside); kw_len — try_keyword scratch
at_stmt:
    .byte 0
kw_len:
    .byte 0
kw_full:                        ; whole length of the keyword just matched
    .byte 0

; dry — $FF in the check's dry run, 0 when writing; rt_d / rt_max —
; round-trip bookkeeping (see rt_add); bound — scan_bound's running total
dry:
    .byte 0
rt_d:
    .word 0
rt_max:
    .word 0
bound:
    .word 0
bound_ovf:
    .byte 0

; seg_end — end of the run of text SRC_PTR is in; seg_idx — which run
seg_end:
    .word 0
seg_idx:
    .byte 0

; Writing: out_len — bytes of the current line in line_out; too_long —
; nonzero once it has passed 256; direct — $FF while a too-long line is
; redone straight to the file; line_src / line_addr — SRC_PTR and
; BASIC_ADDR at the start of the line; io_err — ST after a failed write
out_len:
    .byte 0
too_long:
    .byte 0
direct:
    .byte 0
line_src:
    .word 0
line_addr:
    .word 0
io_err:
    .byte 0
out_x:
    .byte 0

; ============================================================================
; Keyword table and its first-letter index (kwtab.inc).
;
; ============================================================================

    kw_index
    kw_table

; The line being written (see line_done). After the tables so the
; module's file does not carry 256 bytes of nothing: it is not part of
; the image, just the memory that follows it.
line_out = *
.assert line_out + 256 <= MOD_LO_BASE + MOD_LO_SIZE, error, "modtok: no room for the line buffer"
