; ============================================================================
; colorize.asm — Syntax colorizer for PETProject
;
; .include'd by editor.asm. Provides colorize_line, called once per row by
; the row renderer (rv_row_loop) between fetch_line and the blit.
;
; ── Design ──────────────────────────────────────────────────────────────────
;
; colorize_line works on the flat copy of the line that fetch_line left in
; LINE_BUF, and writes one color per line column into COLOR_BUF. It never
; touches the gap buffer or color RAM: the renderer copies the visible
; columns of COLOR_BUF to color RAM together with the characters.
;
; The line is always parsed from its first column, including the part
; scrolled off to the left, because the syntax state depends on it. It
; stops at ROW_END: the end of the line or the right edge of the window.
; Keyword lookahead reads LINE_BUF directly; the 0 that fetch_line puts
; after the text matches no keyword, so a compare cannot run off the line.
;
; ── Syntax states ───────────────────────────────────────────────────────────
;
; The state is the position in the code: each state is a loop of its own
; that falls or jumps into the next one.
;
;   BASIC:     line number digits, spaces, then "normal" (keywords,
;              operators, literals), with a string loop and a REM loop
;   Assembly:  start of line, label, mnemonic / directive, operand,
;              string, comment
;
; ── Color scheme (C64 color indices) ────────────────────────────────────────
;
;   Line numbers  COL_LINENUM  yellow     (7)
;   Keywords      COL_KEYWORD  cyan       (3)
;   Strings       COL_STRING   green      (5)
;   REM comments  COL_REM      dark gray (11)
;   Everything else            SETTING_FG (user's text color)
;
;   Assembly: labels cyan (3), mnemonics yellow (7), directives orange (8),
;   comments light gray (15), strings green (5).
;
; ── Zero page ───────────────────────────────────────────────────────────────
;
;   Y            line column, throughout
;   ROW_END      (editor.asm) one past the last column to color
;   CLR_KWLEN    keyword length from col_match_kw / the mnemonic color
;   CLR_CTMP     keyword table pointer (col_match_kw)
;   TXT_PTR      LINE_BUF + column of the word being matched (col_match_kw)
;
;   Aliases to editor zero page that is not live while a row is drawn:
;     CLR_TMP      →  TMP        candidate index in col_match_kw
;     CLR_Y        →  COL_SAVE   column saved across col_match_kw
;     CLR_PREVLET  →  SAVED_X    1 = the previous char was a letter
;
; ============================================================================

; ── Aliases to existing ZP variables ────────────────────────────────────────
; These reuse bytes already declared in editor.asm — no new .res needed.

CLR_TMP     = TMP           ; col_match_kw: index of the candidate being tried
CLR_Y       = COL_SAVE      ; col_match_kw: the caller's line column
; Word-start flag for the keyword scan: 1 means the previous character was
; a letter, so the current letter is mid-word and cannot begin a keyword —
; letting us skip the table scan for it.
CLR_PREVLET = SAVED_X

; ── Color constants (adjust to taste) ───────────────────────────────────────

COL_LINENUM     = 7         ; yellow
COL_KEYWORD     = 3         ; cyan
COL_STRING      = 5         ; green
COL_REM         = 11        ; dark gray

; ── State constants (held in X register) ────────────────────────────────────

STATE_LINENUM   = 0
STATE_SPACE     = 1
STATE_NORMAL    = 2
STATE_STRING    = 3
STATE_REM       = 4

; ── Assembly colorizer state constants ──────────────────────────────────────

STATE_ASM_SOL     = 5    ; start of line
STATE_ASM_LABEL   = 6    ; consuming a label identifier
STATE_ASM_MNEM    = 7    ; consuming mnemonic or directive
STATE_ASM_OPERAND = 8    ; after mnemonic — operand territory
STATE_ASM_COMMENT = 9    ; after ';' — comment to end of line
STATE_ASM_STRING  = 10   ; inside "..." in operand

; ── Assembly color constants ─────────────────────────────────────────────────
; Deliberately reuse BASIC color values for visual consistency.

COL_ASM_LABEL     = 3    ; cyan  — labels (was 6, which is blue: unreadable on black)
COL_ASM_MNEM      = 7    ; yellow — mnemonics (LDA, JSR, etc.)
COL_ASM_DIRECTIVE = 8    ; orange — .byte .word .org .text *=
COL_ASM_COMMENT   = 15   ; light gray — ; comments
COL_ASM_STRING    = 5    ; green — strings in .text/.byte

; ============================================================================
; ============================================================================
; kw_strtab — concatenated PETSCII keyword strings, in token order ($80-$CB).
; No terminators; use kw_len_tab for each entry's length.
; Used by col_match_kw (via the first-letter index below) and tab completion.
; Stored as lowercase so ca65 -t c64 produces uppercase PETSCII ($41-$5A).
;
; Each entry goes through the KW macro, which emits exactly the same bytes a
; plain .byte would, and also records the entry's offset into kw_strtab and
; its first character (kw_off_<n> / kw_ch0_<n>, n = token - $80). The
; first-letter index used by col_match_kw (kw_let_start / kw_cand_*, after
; kw_len_tab) is generated from those, so it cannot drift from this table.
; ============================================================================
KW_N .set 0
.macro KW str
    .ident(.sprintf("kw_off_%d", KW_N)) = * - kw_strtab
    .ident(.sprintf("kw_ch0_%d", KW_N)) = .strat(str, 0)
    .if .strlen(str) > 1
        .ident(.sprintf("kw_ch1_%d", KW_N)) = .strat(str, 1)
    .endif
    .byte str
    KW_N .set KW_N + 1
.endmacro

kw_strtab:
    KW "end"         ; $80  3
    KW "for"         ; $81  3
    KW "next"        ; $82  4
    KW "data"        ; $83  4
    KW "input#"      ; $84  6
    KW "input"       ; $85  5
    KW "dim"         ; $86  3
    KW "read"        ; $87  4
    KW "let"         ; $88  3
    KW "goto"        ; $89  4
    KW "run"         ; $8A  3
    KW "if"          ; $8B  2
    KW "restore"     ; $8C  7
    KW "gosub"       ; $8D  5
    KW "return"      ; $8E  6
    KW "rem"         ; $8F  3
    KW "stop"        ; $90  4
    KW "on"          ; $91  2
    KW "wait"        ; $92  4
    KW "load"        ; $93  4
    KW "save"        ; $94  4
    KW "verify"      ; $95  6
    KW "def"         ; $96  3
    KW "poke"        ; $97  4
    KW "print#"      ; $98  6
    KW "print"       ; $99  5
    KW "cont"        ; $9A  4
    KW "list"        ; $9B  4
    KW "clr"         ; $9C  3
    KW "cmd"         ; $9D  3
    KW "sys"         ; $9E  3
    KW "open"        ; $9F  4
    KW "close"       ; $A0  5
    KW "get"         ; $A1  3
    KW "new"         ; $A2  3
    KW "tab("        ; $A3  4
    KW "to"          ; $A4  2
    KW "fn"          ; $A5  2
    KW "spc("        ; $A6  4
    KW "then"        ; $A7  4
    KW "not"         ; $A8  3
    KW "step"        ; $A9  4
    KW "+"           ; $AA  1
    KW "-"           ; $AB  1
    KW "*"           ; $AC  1
    KW "/"           ; $AD  1
    KW "^"           ; $AE  1
    KW "and"         ; $AF  3
    KW "or"          ; $B0  2
    KW ">"           ; $B1  1
    KW "="           ; $B2  1
    KW "<"           ; $B3  1
    KW "sgn"         ; $B4  3
    KW "int"         ; $B5  3
    KW "abs"         ; $B6  3
    KW "usr"         ; $B7  3
    KW "fre"         ; $B8  3
    KW "pos"         ; $B9  3
    KW "sqr"         ; $BA  3
    KW "rnd"         ; $BB  3
    KW "log"         ; $BC  3
    KW "exp"         ; $BD  3
    KW "cos"         ; $BE  3
    KW "sin"         ; $BF  3
    KW "tan"         ; $C0  3
    KW "atn"         ; $C1  3
    KW "peek"        ; $C2  4
    KW "len"         ; $C3  3
    KW "str$"        ; $C4  4
    KW "val"         ; $C5  3
    KW "asc"         ; $C6  3
    KW "chr$"        ; $C7  4
    KW "left$"       ; $C8  5
    KW "right$"      ; $C9  6
    KW "mid$"        ; $CA  4
    KW "go"          ; $CB  2
    KW "assemble"   ; $CC  8
    KW "include"    ; $CD  7
    KW "runprog"    ; $CE  7
    KW "scratch"    ; $CF  7
    KW "delete"     ; $D0  6
    KW "exists"     ; $D1  6
    KW "rename"     ; $D2  6
    KW "status"     ; $D3  6
    KW "drive"      ; $D4  5
    KW "onerr"      ; $D5  5
    KW "pause"      ; $D6  5
    KW "copy"       ; $D7  4
    KW "dir"        ; $D8  3

; kw_len_tab — display width (screen columns) for each C64 BASIC 2.0 keyword.
; Indexed by (token_byte - $80). 76 entries for tokens $80-$CB.
; Used by colorize_row to emit the right number of COL_KEYWORD colors when
; a pre-tokenized keyword token is encountered in the buffer.
; ============================================================================
kw_len_tab:
    .byte 3   ; $80 END
    .byte 3   ; $81 FOR
    .byte 4   ; $82 NEXT
    .byte 4   ; $83 DATA
    .byte 6   ; $84 INPUT#
    .byte 5   ; $85 INPUT
    .byte 3   ; $86 DIM
    .byte 4   ; $87 READ
    .byte 3   ; $88 LET
    .byte 4   ; $89 GOTO
    .byte 3   ; $8A RUN
    .byte 2   ; $8B IF
    .byte 7   ; $8C RESTORE
    .byte 5   ; $8D GOSUB
    .byte 6   ; $8E RETURN
    .byte 3   ; $8F REM
    .byte 4   ; $90 STOP
    .byte 2   ; $91 ON
    .byte 4   ; $92 WAIT
    .byte 4   ; $93 LOAD
    .byte 4   ; $94 SAVE
    .byte 6   ; $95 VERIFY
    .byte 3   ; $96 DEF
    .byte 4   ; $97 POKE
    .byte 6   ; $98 PRINT#
    .byte 5   ; $99 PRINT
    .byte 4   ; $9A CONT
    .byte 4   ; $9B LIST
    .byte 3   ; $9C CLR
    .byte 3   ; $9D CMD
    .byte 3   ; $9E SYS
    .byte 4   ; $9F OPEN
    .byte 5   ; $A0 CLOSE
    .byte 3   ; $A1 GET
    .byte 3   ; $A2 NEW
    .byte 4   ; $A3 TAB(
    .byte 2   ; $A4 TO
    .byte 2   ; $A5 FN
    .byte 4   ; $A6 SPC(
    .byte 4   ; $A7 THEN
    .byte 3   ; $A8 NOT
    .byte 4   ; $A9 STEP
    .byte 1   ; $AA +
    .byte 1   ; $AB -
    .byte 1   ; $AC *
    .byte 1   ; $AD /
    .byte 1   ; $AE ^
    .byte 3   ; $AF AND
    .byte 2   ; $B0 OR
    .byte 1   ; $B1 >
    .byte 1   ; $B2 =
    .byte 1   ; $B3 <
    .byte 3   ; $B4 SGN
    .byte 3   ; $B5 INT
    .byte 3   ; $B6 ABS
    .byte 3   ; $B7 USR
    .byte 3   ; $B8 FRE
    .byte 3   ; $B9 POS
    .byte 3   ; $BA SQR
    .byte 3   ; $BB RND
    .byte 3   ; $BC LOG
    .byte 3   ; $BD EXP
    .byte 3   ; $BE COS
    .byte 3   ; $BF SIN
    .byte 3   ; $C0 TAN
    .byte 3   ; $C1 ATN
    .byte 4   ; $C2 PEEK
    .byte 3   ; $C3 LEN
    .byte 4   ; $C4 STR$
    .byte 3   ; $C5 VAL
    .byte 3   ; $C6 ASC
    .byte 4   ; $C7 CHR$
    .byte 5   ; $C8 LEFT$
    .byte 6   ; $C9 RIGHT$
    .byte 4   ; $CA MID$
    .byte 2   ; $CB GO
    .byte 8   ; $CC ASSEMBLE
    .byte 7   ; $CD INCLUDE
    .byte 7   ; $CE RUNPROG
    .byte 7   ; $CF SCRATCH
    .byte 6   ; $D0 DELETE
    .byte 6   ; $D1 EXISTS
    .byte 6   ; $D2 RENAME
    .byte 6   ; $D3 STATUS
    .byte 5   ; $D4 DRIVE
    .byte 5   ; $D5 ONERR
    .byte 5   ; $D6 PAUSE
    .byte 4   ; $D7 COPY
    .byte 3   ; $D8 DIR

; ============================================================================
; First-letter keyword index for col_match_kw (generated from the KW entries).
;
; kw_cand_tok/kw_cand_off list every keyword that starts with a letter,
; grouped by first letter (A..Z) and in token order within each group, so
; scanning one group visits exactly the entries the old full-table scan
; could have matched, in the same order: the first full match is the same.
;   kw_cand_tok:  bits 0-6 = token - $80, bit 7 = bit 8 of the kw_strtab offset
;   kw_cand_off:  low byte of the kw_strtab offset
; kw_let_start: per letter, index of its first candidate; $FF = no keyword.
; kw_cand_ch1 (below) marks the last candidate of each group.
; ============================================================================
KW_COUNT = KW_N
.assert KW_COUNT = $D9 - $80, error, "kw_strtab must hold tokens $80-$D8"
.assert .ident(.sprintf("kw_off_%d", KW_COUNT - 1)) < 512, error, "kw_strtab offset exceeds 9 bits"

kw_let_start:
KW_C .set 0
.repeat 26, L
    KW_F .set $FF
    .repeat KW_COUNT, T
        .if .ident(.sprintf("kw_ch0_%d", T)) = $41 + L
            .if KW_F = $FF
                KW_F .set KW_C
            .endif
            KW_C .set KW_C + 1
        .endif
    .endrep
    .byte KW_F
.endrep

.macro KW_CAND_TABLE hi
    .repeat 26, L
        .repeat KW_COUNT, T
            .if .ident(.sprintf("kw_ch0_%d", T)) = $41 + L
                .if hi
                    .byte T | ((.ident(.sprintf("kw_off_%d", T)) >> 1) & $80)
                .else
                    .byte <.ident(.sprintf("kw_off_%d", T))
                .endif
            .endif
        .endrep
    .endrep
.endmacro

kw_cand_tok:    KW_CAND_TABLE 1
kw_cand_off:    KW_CAND_TABLE 0
.assert kw_cand_off - kw_cand_tok = KW_C, error, "kw_cand table size mismatch"

; kw_cand_ch1: per candidate, the keyword's SECOND character, with bit 7 set
; on the last candidate of its letter group. col_match_kw rejects on this
; byte before it builds a pointer to the keyword — most candidates fail
; here — and it is how the scan knows where a group ends.
kw_cand_ch1:
.repeat 26, L
    KW_P .set $FF
    .repeat KW_COUNT, T
        .if .ident(.sprintf("kw_ch0_%d", T)) = $41 + L
            .if KW_P <> $FF
                .byte .ident(.sprintf("kw_ch1_%d", KW_P))
            .endif
            KW_P .set T
        .endif
    .endrep
    .if KW_P <> $FF
        .byte .ident(.sprintf("kw_ch1_%d", KW_P)) | $80
    .endif
.endrep
.assert * - kw_cand_ch1 = KW_C, error, "kw_cand_ch1 size mismatch"

; ============================================================================
; colorize_line
;
; Entry:  LINE_BUF / LINE_LEN = the line (fetch_line), ROW_END = one past
;         the last column to color (<= LINE_LEN).
; Exit:   COLOR_BUF[0..ROW_END) written. A, X, Y clobbered.
; ============================================================================

colorize_line:
    lda IS_BASIC
    bne @is_basic
    jmp colorize_line_asm          ; IS_BASIC=0 → assembly syntax highlighting

@is_basic:
    ldy #0
    sty CLR_PREVLET                ; no previous letter at line start

    ; ------------------------------------------------------------------
    ; Leading decimal digits — the line number
    ; ------------------------------------------------------------------
@linenum:
    cpy ROW_END
    bcs @ret
    lda LINE_BUF,y
    cmp #'0'
    bcc @spaces
    cmp #'9'+1
    bcs @spaces
    lda #COL_LINENUM
    sta COLOR_BUF,y
    iny
    bne @linenum                   ; (always: Y < ROW_END <= 255)

    ; ------------------------------------------------------------------
    ; Spaces between the line number and the first statement
    ; ------------------------------------------------------------------
@spaces:
    cpy ROW_END
    bcs @ret
    lda LINE_BUF,y
    cmp #$20
    bne @normal
    lda SETTING_FG
    sta COLOR_BUF,y
    iny
    bne @spaces                    ; (always)

@ret:
    rts

    ; ------------------------------------------------------------------
    ; Normal — keyword scan, quote detection, literal fallback
    ; ------------------------------------------------------------------
@literal:
    lda SETTING_FG
    sta COLOR_BUF,y
    iny
@normal:
    cpy ROW_END
    bcs @ret
    lda LINE_BUF,y

    ; String literal?
    cmp #$22
    beq @string

    ; --------------------------------------------------------------
    ; Decide whether a keyword match is even worth attempting here.
    ;
    ;   Letter ($41-$5A): attempt ONLY at a word start, i.e. when the
    ;                     previous char was not a letter (CLR_PREVLET=0).
    ;                     Mid-identifier letters can't begin a keyword,
    ;                     so skip the whole table scan for them.
    ;   Operator (+ - * / ^ > = <): single-char keywords, always
    ;                     keyword-colored.
    ;   Anything else:    plain literal.
    ; --------------------------------------------------------------
    cmp #$41
    bcc @not_letter
    cmp #$5A+1
    bcs @not_letter
    ldx CLR_PREVLET
    bne @literal                   ; mid-word letter (flag stays set)
    jsr col_match_kw               ; A = the letter; C=1 → CLR_KWLEN, KW_TOKEN
    bcs @keyword
    ; No keyword here: the letter starts an identifier, so the rest of
    ; the word is skipped.
    inc CLR_PREVLET                ; 0 → 1
    bne @literal                   ; (always)

@not_letter:
    ldx #0
    stx CLR_PREVLET
    ; Operators * + - / < = > ^ get the keyword color. ($2A-$2F are
    ; * + , - . / and $3C-$3E are < = >.)
    cmp #$2A
    bcc @literal
    cmp #$30
    bcs @op_high
    cmp #$2C                       ; ','
    beq @literal
    cmp #$2E                       ; '.'
    beq @literal
    bne @operator                  ; (always)
@op_high:
    cmp #$5E                       ; '^'
    beq @operator
    cmp #$3C
    bcc @literal
    cmp #$3F
    bcs @literal
@operator:
    lda #COL_KEYWORD
    sta COLOR_BUF,y
    iny
    bne @normal                    ; (always)

    ; Matched: paint CLR_KWLEN cells with the keyword color (as many as
    ; are inside ROW_END).
@keyword:
    ldx CLR_KWLEN
@kw_paint:
    cpy ROW_END
    bcs @ret
    lda #COL_KEYWORD
    sta COLOR_BUF,y
    iny
    dex
    bne @kw_paint
    ; The char after a complete keyword is, by definition, a word start
    ; (CLR_PREVLET is still 0). REM ($8F)? The rest of the line is a comment.
    lda KW_TOKEN
    cmp #$8F
    bne @normal

    ; ------------------------------------------------------------------
    ; REM — everything to the end of the line is COL_REM
    ; ------------------------------------------------------------------
@rem:
    cpy ROW_END
    bcs @ret
    lda #COL_REM
    sta COLOR_BUF,y
    iny
    bne @rem                       ; (always)

    ; ------------------------------------------------------------------
    ; String — COL_STRING from the opening quote through the closing one
    ; ------------------------------------------------------------------
@string:
    ldx #0
    stx CLR_PREVLET
@str_loop:
    lda #COL_STRING
    sta COLOR_BUF,y
    iny
    cpy ROW_END
    bcs @str_ret
    lda LINE_BUF,y
    cmp #$22
    bne @str_loop
    lda #COL_STRING                ; the closing quote
    sta COLOR_BUF,y
    iny
    jmp @normal
@str_ret:
    rts

; ============================================================================
; col_match_kw — keyword match at a word start in LINE_BUF.
;
; The buffer is plain PETSCII text (keywords are NOT tokenized). This
; routine matches the text at LINE_BUF+Y against the keyword table
; (kw_strtab / kw_len_tab, token order $80-$D8) and accepts the first full
; match in token order (INPUT# before INPUT, GOTO before GO, ...).
;
; Only keywords starting with the current letter can match, so the scan goes
; through that letter's group in the first-letter index (kw_let_start /
; kw_cand_*), which holds those keywords in token order: same candidates,
; same order, same result as walking the whole table, but a word start
; tries ~5 entries instead of ~89, and letters no keyword starts with
; (B H J K Q X Y Z) return at once.
;
; A keyword that runs straight into another letter is not one (PRINTER
; must not match PRINT). The char after the last one compared is always
; inside LINE_BUF: at worst it is the 0 that ends the line.
;
; Entry:  A = char at LINE_BUF+Y, a letter ($41-$5A)
; Returns:
;   C=1  match → CLR_KWLEN = char count, KW_TOKEN = token byte ($80-$D8)
;   C=0  no match
; Preserves Y. Clobbers A, X, CLR_CTMP, TXT_PTR, CLR_TMP, CLR_Y,
; CLR_KWLEN, KW_TOKEN.
; ============================================================================

col_match_kw:
    ; ---- First-letter index: no keyword starts with this letter -> done ----
    sec
    sbc #$41
    tax
    lda kw_let_start,x
    bpl @have_cands
    clc                         ; $FF: no candidates (C was set by sbc)
    rts
@have_cands:
    sta CLR_TMP                 ; CLR_TMP = index of first candidate
    sty CLR_Y

    ; TXT_PTR = LINE_BUF + Y: the word
    tya
    clc
    adc #<LINE_BUF
    sta TXT_PTR
    lda #>LINE_BUF
    adc #0
    sta TXT_PTR+1

@mk_try:
    ; Second character first: it rules out most candidates for the cost
    ; of one compare. (At the end of the line it is the 0 terminator.)
    ldx CLR_TMP
    lda kw_cand_ch1,x
    and #$7F
    ldy #1
    cmp (TXT_PTR),y
    bne @mk_next
    ; CLR_CTMP = kw_strtab + 9-bit offset of candidate CLR_TMP
    lda kw_cand_tok,x
    asl                         ; C = offset bit 8
    lda #>kw_strtab
    adc #0
    sta CLR_CTMP+1
    lda kw_cand_off,x
    clc
    adc #<kw_strtab
    sta CLR_CTMP
    bcc :+
    inc CLR_CTMP+1
:   lda kw_cand_tok,x
    and #$7F
    tax                         ; X = token - $80 = index into kw_len_tab
    ora #$80
    sta KW_TOKEN                ; current token being tried
    lda kw_len_tab,x
    sta CLR_KWLEN               ; candidate length
    ldy #2                      ; chars 0 and 1 are known to match
    bne @mk_len                 ; (always)
@mk_cmp:
    lda (CLR_CTMP),y            ; keyword char
    cmp (TXT_PTR),y             ; line char
    bne @mk_next
    iny
@mk_len:
    cpy CLR_KWLEN
    bcc @mk_cmp
    ; ---- Full character match. Reject if the keyword runs straight into
    ; another letter. Y = CLR_KWLEN: the char after the keyword. ----
    lda (TXT_PTR),y
    cmp #$41
    bcc @mk_accept          ; not a letter -> real boundary
    cmp #$5A+1
    bcc @mk_next            ; a letter -> a longer identifier
@mk_accept:
    ldy CLR_Y
    sec
    rts
@mk_next:
    ldx CLR_TMP
    lda kw_cand_ch1,x
    bmi @mk_no_match            ; that was the last one for this letter
    inc CLR_TMP                 ; next candidate
    bne @mk_try                 ; (always)
@mk_no_match:
    ldy CLR_Y
    clc
    rts

; ============================================================================
; colorize_line_asm — assembly source.
;
;   start of line   blanks, then a statement · anything else is a word
;   statement       ';' comment · '.' directive · '*' (as in *=) then the
;                   operand · anything else is a mnemonic
;   word            in column 0, or after a label: a label if it ends in
;                   ':' (then a statement may follow), an equate's name if
;                   '=' comes next, otherwise a mnemonic · ';' '.' '*' there
;                   are as in a statement
;   mnemonic        to the next blank or ';', then the operand
;   operand         text color; '"' opens a string, ';' a comment
;
; A directive after leading blanks ("    .byte 1") used to be colored as a
; mnemonic, and a word in column 0 with no ':' as a label to the end of the
; line.
;
; Same entry and exit as colorize_line.
; ============================================================================

colorize_line_asm:
    ldy #0

    ; ------------------------------------------------------------------
    ; Start of line (and again after a label's ':')
    ; ------------------------------------------------------------------
@sol:
    cpy ROW_END
    bcs @ret
    ldx #COL_ASM_LABEL      ; a word here may be a label...
    lda LINE_BUF,y
    cmp #$20
    beq @blank
    cmp #$09                ; TAB
    bne @stmt

    ; Leading blanks; a word after them is a mnemonic.
@blank:
    lda SETTING_FG
    sta COLOR_BUF,y
    iny
    cpy ROW_END
    bcs @ret
    lda LINE_BUF,y
    cmp #$20
    beq @blank
    cmp #$09
    beq @blank
    ldx #COL_ASM_MNEM       ; ...after blanks it is not
    ; fall through

    ; ------------------------------------------------------------------
    ; First character of a statement, in A; X = the color of a word here
    ; ------------------------------------------------------------------
@stmt:
    cmp #$3B                ; ';' → comment
    bne :+
    jmp @comment
:   cmp #$2A                ; '*' → *= org shorthand
    bne :+
    lda #COL_ASM_DIRECTIVE
    sta COLOR_BUF,y
    iny
    bne @operand            ; (always)
:   cmp #$2E                ; '.' → directive (.byte .word .org .text)
    bne :+
    ldx #COL_ASM_DIRECTIVE
    bne @mnem               ; (always)
:   cpx #COL_ASM_LABEL
    bne @mnem
    jmp @word

    ; ------------------------------------------------------------------
    ; Mnemonic or directive, in color X: to the next blank or ';'
    ; ------------------------------------------------------------------
@mnem:
    stx CLR_KWLEN
@mnem_loop:
    cpy ROW_END
    bcs @ret
    lda LINE_BUF,y
    cmp #$20
    beq @operand
    cmp #$09
    beq @operand
    cmp #$3B
    beq @comment
    lda CLR_KWLEN
    sta COLOR_BUF,y
    iny
    bne @mnem_loop          ; (always)

@ret:
    rts

    ; ------------------------------------------------------------------
    ; Operand — text color; watch for '"' (string) and ';' (comment)
    ; ------------------------------------------------------------------
@operand:
    cpy ROW_END
    bcs @ret
    lda LINE_BUF,y
    cmp #$3B
    beq @comment
    cmp #$22
    beq @string
    lda SETTING_FG
    sta COLOR_BUF,y
    iny
    bne @operand            ; (always)

    ; ------------------------------------------------------------------
    ; String — green from the opening quote through the closing one
    ; ------------------------------------------------------------------
@string:
    lda #COL_ASM_STRING
    sta COLOR_BUF,y
    iny
    cpy ROW_END
    bcs @ret
    lda LINE_BUF,y
    cmp #$22
    bne @string
    lda #COL_ASM_STRING     ; the closing quote
    sta COLOR_BUF,y
    iny
    bne @operand            ; (always)

    ; ------------------------------------------------------------------
    ; Comment — everything to the end of the line
    ; ------------------------------------------------------------------
@comment:
    cpy ROW_END
    bcs @ret
    lda #COL_ASM_COMMENT
    sta COLOR_BUF,y
    iny
    bne @comment            ; (always)

    ; ------------------------------------------------------------------
    ; A word at the start of the line, or after a label: label color up
    ; to and including a ':', then start of line again. If it ends at a
    ; blank, ';' or '=' instead, look past the blanks: '=' makes it an
    ; equate's name (label color), anything else a mnemonic in column 0.
    ; ------------------------------------------------------------------
@word:
    sty CLR_Y               ; where the word starts
@word_loop:
    lda LINE_BUF,y
    cmp #$3A
    beq @colon
    cmp #$20
    beq @word_end
    cmp #$09
    beq @word_end
    cmp #$3B
    beq @word_end
    cmp #$3D
    beq @word_end
    lda #COL_ASM_LABEL
    sta COLOR_BUF,y
    iny
    cpy ROW_END
    bcc @word_loop
    ; (the window ends inside the word: what follows it still decides)
@word_end:
    ; Look ahead in LINE_BUF itself, which holds the whole line and a 0
    ; after it: first to the end of the word, then past any blanks.
    tya
    tax
@peek_word:
    lda LINE_BUF,x
    beq @is_mnem            ; the line ends with the word
    cmp #$3A
    beq @to_operand         ; ':' beyond the window: a label after all
    cmp #$3D
    beq @to_operand         ; '=': an equate's name
    cmp #$3B
    beq @is_mnem
    cmp #$20
    beq @peek_blank
    cmp #$09
    beq @peek_blank
    inx
    bne @peek_word
@peek_blank:
    inx
    lda LINE_BUF,x
    cmp #$20
    beq @peek_blank
    cmp #$09
    beq @peek_blank
    cmp #$3D
    beq @to_operand
@is_mnem:
    ; A mnemonic in column 0: color the word again.
    sty CLR_TMP
    ldx CLR_Y
    lda #COL_ASM_MNEM
:   cpx CLR_TMP
    bcs @to_operand
    sta COLOR_BUF,x
    inx
    bne :-                  ; (always)
@to_operand:
    jmp @operand
@colon:
    lda #COL_ASM_LABEL
    sta COLOR_BUF,y
    iny
    jmp @sol
