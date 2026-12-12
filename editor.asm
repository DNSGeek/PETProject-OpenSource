;
; PETPROJECT — Editor (releases are git tags; see the GitHub releases page)
;

.setcpu "6502"

; ============================================================================
; Kernal routines
; ============================================================================

GETIN        = $FFE4
SETLFS       = $FFBA
SETNAM       = $FFBD
OPEN         = $FFC0
CLOSE        = $FFC3
CHKIN        = $FFC6
CHKOUT       = $FFC9
CLRCHN       = $FFCC
CHRIN        = $FFCF
CHROUT       = $FFD2
LOAD         = $FFD5
SAVE         = $FFD8
READST       = $FFB7               ; read I/O status word into A

; Kernal zero-page variables
FA           = $BA                 ; current device number (kernal ZP)

; ============================================================================
; System locations
; ============================================================================

JIFFY_LO     = $A2                 ; jiffy counter low byte (updated by IRQ)
.ifdef TARGET_C128
RPTFLG       = C128_KEYRPT         ; KERNAL key-repeat control: $80 = all keys ($0A22, c128.inc)
.else
RPTFLG       = $028A               ; KERNAL key-repeat control: $80 = all keys
.endif
                                   ; repeat, $40 = none, $00 = cursor/space/del
                                   ; only (the power-on default)
RPTFLG_ALL   = $80                 ; value that makes every key auto-repeat

; Warm-boot communication block. Lives at $0200 (start of page 2).
; On cold boot this area is uninitialised. On IDE-triggered warm boot
; (app finished / NMI stub fired) the stub writes WARM_MAGIC here before
; reloading us, so start: can tell the difference.
;
; Future: when config-file support is added, load_settings will read
; petproject.cfg from disk and overlay these defaults at boot time.
; Nothing else in the boot path needs to change.

BOOT_MAGIC   = $0200               ; 1 byte: $42 = warm boot, anything else = cold
BOOT_FNAME_LEN = $0201             ; 1 byte: length of source filename to reload
BOOT_FNAME   = $0202               ; 16 bytes: source filename ($0202–$0211)
WARM_MAGIC   = $42                 ; sentinel value
RESUME_MAGIC = $52                 ; script runner finished: re-enter, keep buffer intact

; ============================================================================
; Screen / VIC constants
; ============================================================================

SCREEN       = $0400
COLOR        = $D800
COLS         = 40
TOTAL_ROWS   = 25
CONTENT_ROWS = 24                  ; total rows minus the status row

STATUS_ROW   = SCREEN              ; row 0
CONTENT_TOP  = SCREEN + COLS       ; row 1, where the document starts

VIC_BORDER   = $D020
VIC_BG       = $D021
KERNAL_TEXT_COLOR = $0286           ; Kernal current text color (C64; C128 uses $F1)

; ============================================================================
; PETSCII / key constants
; ============================================================================

PET_CR       = $0D
PET_STOP     = $03                 ; RUN/STOP key PETSCII value
PET_SPACE    = $20                 ; PETSCII space
PET_0        = $30                 ; PETSCII '0'
PET_9        = $39                 ; PETSCII '9'
SCR_SPACE    = $20

KEY_F1       = $85                 ; PETSCII for F1 key  (settings)
KEY_F2       = $89                 ; PETSCII for F2 key  (SHIFT+F1 — page up)
KEY_F3       = $86                 ; PETSCII for F3 key  (load)
KEY_F4       = $8A                 ; PETSCII for F4 key  (SHIFT+F3 — page down)
KEY_F5       = $87                 ; PETSCII for F5 key  (save)
KEY_F6       = $8B                 ; PETSCII for F6 key  (SHIFT+F5 — consumed, no action)
KEY_F7       = $88                 ; PETSCII for F7 key  (quit)
KEY_F8       = $8C                 ; PETSCII for F8 key  (SHIFT+F7 — module picker)
KEY_CRSR_RT  = $1D
KEY_CRSR_LT  = $9D
KEY_CRSR_DN  = $11
KEY_CRSR_UP  = $91
KEY_CTRL_F   = $06                 ; CTRL+F — search / replace (loads MODSFR)
KEY_CTRL_I   = $09                 ; CTRL+I — keyword tab completion
KEY_CTRL_N   = $0E                 ; CTRL+N — new file
KEY_CTRL_L   = $0C                 ; CTRL+L — force full screen redraw
KEY_CTRL_R   = $12                 ; CTRL+R - Run a script

; ============================================================================
; Default color values
; Stored in SETTING_BORDER / SETTING_BG / SETTING_FG at runtime so the
; user can change them from the settings popover without recompiling.
; ============================================================================

DEFAULT_FG_COLOR     = $0E        ; light blue
DEFAULT_STATUS_COLOR = $01        ; white  (status row — not user-adjustable yet)
DEFAULT_BORDER_COLOR = $06        ; blue
DEFAULT_BG_COLOR     = $00        ; black

; ---- Modal prompt ("attention") bar ------------------------------------
; A modal prompt repaints the whole status row as a reverse-video bar so it
; is impossible to mistake for the ambient (idle) status line. Reverse video
; (screen-code bit 7 set) renders each cell as a solid block in the color-RAM
; color with the glyph knocked out in the screen background color — i.e. a
; bright bar with dark lettering. modal_exit calls render_status to restore.
MODAL_BAR_COLOR      = $07        ; yellow — the alert bar color
SCR_REVERSE          = $80        ; OR into a screen code for reverse video

; The working buffer has no size constant of its own: it runs from work_buf
; to work_buf_end (see the end of the BSS segment). On the C64 that is all
; the RAM between the editor's variables and EDITOR_END; on the C128 it is
; bank 1, $4000-$BFFE (layout.inc).

; ============================================================================
; Zero-page allocations
; ============================================================================

; Module zero-page map (ZP_EDITOR / ZP_SCRATCH / ...) and the per-target
; memory layout (load addresses, buffer size). Included here, outside any
; segment, so nothing they define can land in the .zeropage block below.
.include "zp.inc"
.include "layout.inc"
.ifdef TARGET_C128
.include "c128.inc"                ; MMU, SETBNK, programmable keys, BASIC entry
.endif

.zeropage

GAP_START:    .res 2
GAP_END:      .res 2
BUF_PTR:      .res 2
SCREEN_PTR:   .res 2
TOP_LINE:     .res 2
LEFT_COL:     .res 1
TMP:          .res 2
SAVED_X:      .res 1        ; lookup_screen uses this to preserve X
CURSOR_ROW:   .res 1        ; visible row 0..23 in content area
CURSOR_COL:   .res 1        ; visible column 0..39 (after LEFT_COL applied)
COL_SAVE:     .res 1        ; saved column for up/down movement
TXT_PTR:      .res 2        ; text/buffer scratch pointer (never screen RAM)
LPTR:         .res 2        ; load/save label pointer (loadsave.asm)
CLR_PTR:      .res 2        ; color RAM row pointer
CLR_KWLEN:    .res 1        ; keyword length returned by col_try_keyword
CLR_CTMP:     .res 2        ; colortab walk pointer (col_try_keyword internal)

; col_try_keyword needs one byte of scratch for the matched token byte.
; It borrows the first byte of the *module* scratch pool rather than
; spending one of the editor's own reserved bytes — safe only because the
; editor never calls tokenizer code directly. This is the one place the
; editor reaches across into module zero page, so it must track any
; relocation of that pool: hence zp.inc rather than a literal. See
; docs/c128-port-notes.md ("Cross-tier alias").
KW_TOKEN      = ZP_SCRATCH+0 ; token byte from col_try_keyword (colorize scratch)

; ---- Link-time checks against the real placement of the block above ----
; petproject.cfg defines __ZP_START__/__ZP_SIZE__ (define = yes). The block
; must sit exactly where zp.inc says it does (modsfr.asm derives its editor
; ZP offsets from ZP_EDITOR, and zp.inc's disjointness asserts use it), and
; the six symbols modsfr borrows must keep their declaration-order offsets.
.import __ZP_START__: absolute, __ZP_SIZE__: absolute
.assert __ZP_START__ = ZP_EDITOR, lderror, "petproject.cfg ZP start does not match ZP_EDITOR in zp.inc"
.assert __ZP_SIZE__ = ZP_EDITOR_LEN, lderror, "petproject.cfg ZP size does not match ZP_EDITOR_LEN in zp.inc"
.assert GAP_START  = ZP_EDITOR + $00, lderror, "GAP_START moved; update modsfr.asm ZP_GAP_START"
.assert GAP_END    = ZP_EDITOR + $02, lderror, "GAP_END moved; update modsfr.asm ZP_GAP_END"
.assert CURSOR_ROW = ZP_EDITOR + $0E, lderror, "CURSOR_ROW moved; update modsfr.asm ZP_CURSOR_ROW"
.assert CURSOR_COL = ZP_EDITOR + $0F, lderror, "CURSOR_COL moved; update modsfr.asm ZP_CURSOR_COL"
.assert TXT_PTR    = ZP_EDITOR + $11, lderror, "TXT_PTR moved; update modsfr.asm WORK_PTR"
.assert LPTR       = ZP_EDITOR + $13, lderror, "LPTR moved; update modsfr.asm LPTR"


; The load address and the SYS target come from layout.inc (EDITOR_LOAD:
; $0801 on the C64, $1C01 on the C128). The linker config must place STARTUP
; at the same address — asserted at link time so petproject*.cfg and
; layout.inc cannot disagree.
.import __STARTUP_LOAD__: absolute, __MAIN_START__: absolute, __MAIN_SIZE__: absolute
.assert __STARTUP_LOAD__ = EDITOR_LOAD, lderror, "linker config places STARTUP somewhere other than layout.inc EDITOR_LOAD"
.assert __MAIN_START__ + __MAIN_SIZE__ = EDITOR_END, lderror, "linker config MAIN end disagrees with layout.inc EDITOR_END"

.segment "LOADADDR"
.export __LOADADDR__
__LOADADDR__:
    .word EDITOR_LOAD

; ============================================================================
; BASIC stub: 10 SYS <EDITOR_LOAD+12>  (2061 on the C64, 7181 on the C128)
; ============================================================================

.segment "STARTUP"

; BASIC stub: 10 SYS n  (12 bytes at EDITOR_LOAD, jumps to EDITOR_LOAD+12)
; NOTE: uses non-local label _basic_end instead of @next.
; ca65 local labels (@foo) are scoped between non-local labels; with no
; non-local label preceding this segment, @next silently resolved to $0000,
; corrupting the next-line link and shifting start: 2 bytes forward so
; SYS 2061 landed on a BRK instead of the entry point.
    .word _basic_end                ; pointer to next BASIC line (= EDITOR_LOAD+10)
    .word 10                        ; line number
    .byte $9E                       ; SYS token
    .byte .sprintf("%d", EDITOR_LOAD + 12)  ; argument: start: is at EDITOR_LOAD+12
    .byte 0                         ; end-of-line
_basic_end:
    .word 0                         ; end-of-program

; ============================================================================
; Entry point — cold vs warm boot
; ============================================================================

.code

start:
    ; Verify the BASIC stub above is exactly 12 bytes so SYS 2061 lands here.
    ; If this assertion fires, the stub changed size — update "2061" to match.
    .assert * = EDITOR_LOAD + 12, error, "BASIC SYS address mismatch: start: must be at EDITOR_LOAD+12 (the SYS target in the BASIC stub)"
.ifdef TARGET_C128
    jmp c128_entry
    ; ---- Far-access API for the modules (FAR_* in layout.inc) ----------
    ; Fixed-position jump table: modules run in bank 0 and reach the bank-1
    ; buffer only through here. Must stay exactly at FAR_API, one 3-byte
    ; JMP per entry, in this order.
far_api:
    jmp far_lda_ptr0
    jmp far_sta_ptr0
    jmp far_lda_ptr1
    jmp far_sta_ptr1
    jmp far_lda_ptr2
    jmp far_sta_ptr2
    jmp far_lda_ptr3
    jmp far_sta_ptr3
    jmp far_lda_txtptr
    jmp far_sta_txtptr
    jmp far_lda_lptr
    jmp far_sta_lptr
    jmp far_lda_scr4
    jmp far_sta_scr4
    .assert far_api = FAR_API, lderror, "far_api jump table is not at FAR_API (layout.inc)"
    .assert * = FAR_API + FAR_API_ENTRIES * 3, error, "far_api jump table has the wrong number of entries"

c128_entry:
    ; FIRST thing on the C128: the boot sector (or a SYS) hands us BASIC's
    ; memory map ($00 — BASIC ROM over $4000-$BFFF). Our whole image is
    ; below $4000, so it is visible in every map; switch to bank 0 with
    ; I/O and KERNAL ROM for the setup in c128_init, which then moves the
    ; session to bank 1 once the common area is enlarged.
    lda #C128_CFG_SESSION
    sta C128_MMU_CR
.endif
    ; The editor never returns to BASIC's SYS handler.  Reset the stack now
    ; to discard BASIC's call frames so OPEN/CHKIN frames have room to run.
    ldx #$FF
    txs
.ifdef TARGET_C128
    jsr c128_init                  ; SETBNK, 40 columns, C64-style F-keys
.endif
    jsr build_screen_lookup

    ; Enable auto-repeat on ALL keys. The KERNAL default ($00) repeats only the
    ; cursor keys, space, and INST/DEL, so a held letter would emit just one
    ; character. An editor wants every key to repeat while held.
    lda #RPTFLG_ALL
    sta RPTFLG

    ; Check for warm-boot magic written by the NMI/exit stub.
    lda BOOT_MAGIC
    cmp #RESUME_MAGIC
    beq @resume                    ; script runner finished — buffer already in RAM
    cmp #WARM_MAGIC
    beq warm_start
    jmp cold_start                 ; neither magic — cold start

@resume:
    ; MODSCRH's hnd_end_script restored the full IDE image (including the gap
    ; buffer the user was editing) from the REU before jumping here, and reset
    ; the stack above. Settings are still live in RAM. So we skip all init and
    ; just repaint + resume the input loop, preserving the buffer exactly.
    lda #0
    sta BOOT_MAGIC                 ; consume the magic so next boot is cold
    jmp editor_ready

    ; ------------------------------------------------------------------
    ; Cold start — blank buffer, default settings
    ; ------------------------------------------------------------------
cold_start:
    jsr init_settings              ; write defaults into SETTING_* bytes
    jsr load_settings              ; then let a config file overlay them
    jsr setup_screen               ; clear display, init gap buffer
    jmp editor_ready


    ; ------------------------------------------------------------------
    ; Warm start — IDE was reloaded after running user's program.
    ; Restore the source file the user was editing.
    ; ------------------------------------------------------------------
warm_start:
    lda #0
    sta BOOT_MAGIC                 ; consume the magic so next boot is cold

    jsr init_settings              ; apply defaults...
    jsr load_settings              ; ...then let a config file overlay them
    jsr setup_screen_blank         ; clear display, empty gap buffer

    ; Future: if BOOT_FNAME_LEN > 0, call load_file with BOOT_FNAME/LEN.
    ; For now, warm boot just opens a blank buffer (falls into editor_ready).

editor_ready:
    ; BSS is not cleared at load, so the completion state starts as whatever
    ; was in RAM; a stale "cycling" flag made the first CTRL+I rewind the gap
    ; by a garbage length, below the start of the buffer.
    lda #0
    sta COMPL_ACTIVE
    jsr apply_colors               ; push SETTING_* values to VIC + color RAM
    jsr render_status
    jsr ensure_cursor_visible
    jsr render_viewport
    jsr draw_cursor

; ============================================================================
; Main input loop
; ============================================================================

main_loop:
    ; An insert that found no room (do_insert) says so here, once the key
    ; that caused it has been dealt with.
    lda BUF_FULL
    beq :+
    jsr show_buf_full
:
    jsr GETIN
    bne @has_key
    jmp @no_key
@has_key:
    ; Cursor up / down and page up / down keep aiming for the column the
    ; run of them started in (goal_col); any other key ends the run.
    cmp #KEY_CRSR_DN
    beq :+
    cmp #KEY_CRSR_UP
    beq :+
    cmp #KEY_F2
    beq :+
    cmp #KEY_F4
    beq :+
    ldx #0
    stx GOAL_SET
:
    ; ---- CTRL+I (TAB) — keyword completion --------------------------------
    ; Must be checked BEFORE clearing COMPL_ACTIVE so the cycling state
    ; survives to the next press.  Every other key goes through @not_tab,
    ; which clears COMPL_ACTIVE unconditionally.
    cmp #KEY_CTRL_I
    bne @not_tab
    jmp @do_tab
@not_tab:
    pha
    lda #$00
    sta COMPL_ACTIVE
    pla
    ; ---- Function keys ----
    ; Physical keys: F1=settings, F3=load, F5=save, F7=quit.
    ; Shifted variants (F2/F4/F6/F8) are consumed silently to prevent
    ; them falling through to do_insert and corrupting the buffer.
    cmp #KEY_F1
    bne @try_f2
    jmp @do_settings               ; F1 = settings
@try_f2:
    cmp #KEY_F2
    bne @try_f3
    jmp @do_page_up                ; SHIFT+F1 — page up
@try_f3:
    cmp #KEY_F3
    bne @try_f4
    jmp @do_load                   ; F3 = load
@try_f4:
    cmp #KEY_F4
    bne @try_f5
    jmp @do_page_down              ; SHIFT+F3 — page down
@try_f5:
    cmp #KEY_F5
    bne @try_f6
    jmp @do_save                   ; F5 = save
@try_f6:
    cmp #KEY_F6
    bne @try_f7
    jmp @do_load_source            ; F6 (SHIFT+F5) = load raw source (SEQ) file
@try_f7:
    cmp #KEY_F7
    bne @try_f8
    jmp @quit                      ; F7 = quit
@try_f8:
    cmp #KEY_F8
    bne @try_crsr_rt
    jmp @do_modules                  ; F8 (SHIFT+F7) — module picker
@try_crsr_rt:

    ; ---- CTRL+F — search / replace ----
    cmp #KEY_CTRL_F
    bne @try_ctrl_n
    jmp @do_search
@try_ctrl_n:
    ; ---- CTRL+N — new file ----
    cmp #KEY_CTRL_N
    bne @try_crsr_rt2
    jmp @do_new
@try_crsr_rt2:

    ; ---- Cursor movement ----
    ; Right from the end of a line lands on the next row, and left from
    ; the start of one on the row above: the same thing cursor down and
    ; up do to the window (@went_down / @went_up), so neither works the
    ; row out from the top of the screen. At the end or the start of the
    ; text there is nowhere to go.
    cmp #KEY_CRSR_RT
    bne @try_lt
    jsr move_begin
    jsr at_line_end                ; C=1: at a line's end, or the text's
    bcc @rt_go
    lda GAP_END
    cmp #<work_buf_end
    bne :+
    lda GAP_END+1
    cmp #>work_buf_end
    beq @moved_in_line             ; the end of the text
:   jsr cursor_right
    jmp @went_down
@rt_go:
    jsr cursor_right
    jmp @moved_in_line
@try_lt:
    cmp #KEY_CRSR_LT
    bne @try_dn
    jsr move_begin
    jsr at_line_start              ; C=1: at a line's start, or the text's
    bcc @lt_go
    lda GAP_START
    cmp #<work_buf
    bne :+
    lda GAP_START+1
    cmp #>work_buf
    beq @moved_in_line             ; the start of the text
:   jsr cursor_left
    jmp @went_up
@lt_go:
    jsr cursor_left
    ; fall through
@moved_in_line:
    ; The cursor is still on its line: its row and the viewport's top line
    ; cannot have changed, so only the column is worked out again. The full
    ; ensure_cursor_visible walks back over every row above the cursor —
    ; about 30K cycles with the cursor near the bottom of the screen.
    jsr ensure_cursor_col
    lda LEFT_COL
    cmp FP_LEFT_SAVE
    beq :+
    jmp @cmoved_full
:   jsr draw_cursor
    jmp main_loop
@try_dn:
    ; Cursor down / up know which row they end on — the next or the
    ; previous one — so the row is not worked out again from the top of
    ; the screen. Off the bottom or the top edge the view moves by exactly
    ; one line: the rows already on screen are moved (scroll_text_up /
    ; scroll_text_down) and only the new row is drawn.
    cmp #KEY_CRSR_DN
    bne @try_up
    jsr move_begin
    jsr cursor_down                ; C=1: the cursor is on the next line
    bcc @moved_in_line             ; last line: it went to the line's end
@went_down:
    lda CURSOR_ROW
    cmp #CONTENT_ROWS-1
    bcs @off_bottom
    inc CURSOR_ROW
    bne @moved_in_line             ; (always)
@off_bottom:
    ; TOP_LINE := the line after it. Its CR is before the cursor, which
    ; is a screenful further on, so this cannot run into the gap.
    ldy #0
:   lda (TOP_LINE),y
    inc TOP_LINE
    bne :+
    inc TOP_LINE+1
:   cmp #PET_CR
    bne :--
    jsr ensure_cursor_col
    lda LEFT_COL
    cmp FP_LEFT_SAVE
    bne @scrolled_full
    jsr scroll_text_up
    jmp @row_and_cursor
@try_up:
    cmp #KEY_CRSR_UP
    bne @try_return
    jsr move_begin
    jsr cursor_up                  ; C=1: the cursor is on the previous line
    bcc @moved_in_line             ; first line: it went to the line's start
@went_up:
    lda CURSOR_ROW
    beq @off_top
    dec CURSOR_ROW
    jmp @moved_in_line
@off_top:
    jsr line_start_of_cursor       ; TOP_LINE := the cursor's line
    lda TXT_PTR
    sta TOP_LINE
    lda TXT_PTR+1
    sta TOP_LINE+1
    jsr ensure_cursor_col
    lda LEFT_COL
    cmp FP_LEFT_SAVE
    bne @scrolled_full
    jsr scroll_text_down
    jmp @row_and_cursor
@scrolled_full:
    jmp @cmoved_full

    ; ---- Text input ----
@try_return:
    ; RETURN adds a line under the cursor's. The rows below it move down
    ; one (scroll_rows_down) and two rows are drawn, the line that was
    ; split and the new one, instead of all 24. On the bottom row the
    ; window moves down a line instead, as it does for cursor down.
    cmp #$0D                       ; RETURN — insert newline
    bne @try_del
    lda LEFT_COL
    sta FP_LEFT_SAVE
    lda GAP_START                  ; did the CR go in? (the buffer may be full)
    pha
    lda GAP_START+1
    pha
    jsr insert_return
    pla
    tax
    pla
    cmp GAP_START
    bne @ret_new
    cpx GAP_START+1
    bne @ret_new
    jmp main_loop                  ; no: nothing changed (BUFFER FULL is next)
@ret_new:
    lda #$FF
    sta IS_DIRTY
    ldx CURSOR_ROW
    cpx #CONTENT_ROWS-1
    bcs @ret_bottom
    inx
    jsr scroll_rows_down           ; the rows under the cursor's make room
    inc CURSOR_ROW
    bne @ret_draw                  ; (always)
@ret_bottom:
    ; TOP_LINE := the line after it; its CR is a screenful before the
    ; cursor, so this cannot run into the gap.
    ldy #0
:   lda (TOP_LINE),y
    inc TOP_LINE
    bne :+
    inc TOP_LINE+1
:   cmp #PET_CR
    bne :--
    jsr scroll_text_up
@ret_draw:
    jsr ensure_cursor_col
    lda LEFT_COL
    cmp FP_LEFT_SAVE
    beq :+
    jmp @moved_full                ; the window moved sideways: draw it all
:   jsr render_cursor_rows         ; the row above the cursor's, and its own
    jsr draw_cursor
    jmp main_loop

@try_del:
    cmp #$14                       ; INST/DEL — backspace
    bne @try_ctrl_l
    lda LEFT_COL
    sta FP_LEFT_SAVE
    jsr at_line_start              ; C=1: at the start of a line (or of the text)
    bcs @del_cr
    jsr do_backspace
    lda #$FF
    sta IS_DIRTY
    jmp @edited_in_line            ; same one-row repaint as a printable insert
@del_cr:
    lda GAP_START
    cmp #<work_buf
    bne @del_join
    lda GAP_START+1
    cmp #>work_buf
    bne @del_join
    jmp main_loop                  ; start of the text: nothing to delete
@del_join:
    ; DEL at the start of a line joins it to the one above. The rows below
    ; move up one (scroll_rows_up) and two rows are drawn: the joined line
    ; and the line that comes into view at the bottom.
    jsr do_backspace
    lda #$FF
    sta IS_DIRTY
    ldx CURSOR_ROW
    beq @join_top
    jsr scroll_rows_up
    dec CURSOR_ROW
    jsr ensure_cursor_col
    lda LEFT_COL
    cmp FP_LEFT_SAVE
    beq :+
    jmp @moved_full
:   jsr render_cursor_row
    jsr render_bottom_row
    jsr draw_cursor
    jmp main_loop
@join_top:
    ; The line above was off the top of the window: it is the top line
    ; now, and the rows under it show what they did.
    jsr line_start_of_cursor
    lda TXT_PTR
    sta TOP_LINE
    lda TXT_PTR+1
    sta TOP_LINE+1
    jmp @edited_in_line
@try_ctrl_l:
    cmp #KEY_CTRL_L                 ; CTRL+L — force full screen redraw
    bne @try_ctrl_r
    jsr apply_colors
    jsr render_status
    jsr render_viewport
    jsr draw_cursor
    jmp main_loop
@try_ctrl_r:
    cmp #KEY_CTRL_R
    bne @try_insert
    jsr do_run_script
    jmp main_loop
@try_insert:
    ; Printable PETSCII is $20-$7F and $A0-$FF.  Only $00-$1F and $80-$9F
    ; (F-keys, color/control codes) are non-text.  Shifted letters and
    ; graphics ($C1-$DA etc.) are >= $A0 — the renderer already displays
    ; them, so the keyboard path must allow typing them too.
    cmp #$20
    bcc @unhandled                 ; < $20: control chars
    cmp #$80
    bcc @insert_ok                 ; $20-$7F: printable
    cmp #$A0
    bcc @unhandled                 ; $80-$9F: F-keys / control codes
@insert_ok:
    ; ---- Printable insert fast path ----
    ; A printable char only changes the current line, and leaves the cursor
    ; on it: the row and TOP_LINE stand, so only the column is worked out
    ; again (ensure_cursor_col). If that did not scroll the window sideways
    ; (LEFT_COL unchanged), repaint just the cursor's row instead of all 24;
    ; otherwise fall back to a full redraw. A DEL inside a line ends up here
    ; too (@edited_in_line).
    ldx LEFT_COL
    stx FP_LEFT_SAVE
    jsr do_insert                  ; A still holds the key
    ldx #$FF
    stx IS_DIRTY
@edited_in_line:
    jsr ensure_cursor_col
    lda LEFT_COL
    cmp FP_LEFT_SAVE
    bne @moved_full
    ; No scroll — repaint only the cursor's row.
@row_and_cursor:
    jsr render_cursor_row
    jsr draw_cursor
    jmp main_loop
@moved_full:
    jsr render_viewport
    jsr draw_cursor
    jmp main_loop

@unhandled:
    jmp main_loop

@moved:
    ; Cursor-movement fast path. A pure cursor move changes nothing on screen
    ; except which cell is highlighted, so when the viewport does not scroll we
    ; skip the full 24-row render+recolor entirely: the old cursor cell was
    ; already cleared by move_begin, the content rows are still correct, so we
    ; only need to draw the cursor at its new position. This is what made
    ; arrow-key movement slow (especially in asm mode, where the per-row
    ; colorizer cost is higher) — every keypress was repainting the whole screen.
    jsr ensure_cursor_visible
    lda TOP_LINE
    cmp FP_TOP_SAVE
    bne @cmoved_full
    lda TOP_LINE+1
    cmp FP_TOP_SAVE+1
    bne @cmoved_full
    lda LEFT_COL
    cmp FP_LEFT_SAVE
    bne @cmoved_full
    ; No scroll — just draw the cursor at the new cell. No re-render.
    jsr draw_cursor
    jmp main_loop
@cmoved_full:
    ; Viewport scrolled — full redraw (this also clears the old cursor cell).
    jsr render_viewport
    jsr draw_cursor
    jmp main_loop


@no_key:
    ; Blink only if SETTING_BLINK is non-zero.
    lda SETTING_BLINK
    beq @blink_off_always
    lda JIFFY_LO
    and #$10                       ; ~2 Hz blink period
    beq @cursor_off
    jsr draw_cursor
    jmp main_loop
@cursor_off:
    jsr erase_cursor
    jmp main_loop
@blink_off_always:
    jsr draw_cursor                ; blink disabled — cursor always on
    jmp main_loop

    ; ---- Function key handlers (stubs until feature implemented) ----
@do_tab:
    jsr do_tab_complete
    jmp main_loop
@do_settings:
    jsr do_settings_popover
    jmp main_loop
@do_load:
    jsr load_dirty_check            ; unsaved changes? C=1 → cancelled
    bcs @load_cancelled
    jsr do_load_file
    jmp main_loop
@do_load_source:
    jsr load_dirty_check
    bcs @load_cancelled
    jsr do_load_source_file
@load_cancelled:
    jmp main_loop
@do_save:
    jsr do_save_file
    jmp main_loop

@do_modules:
    jsr do_modules_popup
    jmp main_loop

@do_search:
    jsr do_search_replace
    jmp main_loop

@do_new:
    jsr do_new_file
    jmp main_loop

@do_page_up:
    ; Wherever the cursor lands, @moved works the window out: a cursor
    ; above it makes its own line the top one, which costs next to nothing.
    jsr move_begin
    jsr page_up
    jmp @moved

@do_page_down:
    ; The cursor's new row is its old one plus the lines it moved. Inside
    ; the window nothing but the cursor changes. Below it, the window moves
    ; down just far enough to put the cursor on the last row: TOP_LINE goes
    ; forward by the difference, a line at a time. (Finding that row from
    ; scratch walks back over everything between the two, about 90K cycles.)
    jsr move_begin
    jsr page_down                  ; RV_ROWS = lines the cursor went down
    lda CURSOR_ROW
    clc
    adc RV_ROWS
    cmp #CONTENT_ROWS
    bcs :+
    sta CURSOR_ROW
    jmp @moved_in_line
:   sbc #CONTENT_ROWS-1            ; (C=1) lines for the window to move
    tax
@pg_line:
    ldy #0                         ; TOP_LINE := the line after it
:   lda (TOP_LINE),y
    inc TOP_LINE
    bne :+
    inc TOP_LINE+1
:   cmp #PET_CR
    bne :--
    dex
    bne @pg_line
    lda #CONTENT_ROWS-1
    sta CURSOR_ROW
    jsr ensure_cursor_col
    jmp @cmoved_full

@quit:
@check_is_dirty:
    ; If buffer is dirty, prompt "SAVE BEFORE QUIT (Y/N)?"
    lda IS_DIRTY
    beq @quit_now
    jsr quit_dirty_prompt           ; C=1 → cancelled (don't quit)
    bcc @quit_now
    jmp main_loop                   ; user cancelled — back to editing

@quit_now:
    ; Restore default key-repeat before leaving: BASIC cold start does not
    ; touch RPTFLG, so our $80 (all keys repeat) would leak into the
    ; user's BASIC session permanently.
    lda #0
    sta RPTFLG
    ; Clear screen before handing back to BASIC.
    lda #$93                        ; PETSCII clear-screen character
    jsr $FFD2                       ; CHROUT
    ; Hand back to BASIC via its COLD-start entry, NOT warm start.
    ;
    ; At boot we did `ldx #$FF / txs`, discarding BASIC's call stack, and the
    ; editor has overwritten zero page (gap pointers, module scratch, etc.) and page 2
    ; throughout the session. BASIC's warm start ($E37B) assumes its stack and
    ; ZP pointers are still valid, so resuming through it left BASIC with a
    ; corrupted expression stack — the next evaluation (e.g. LOAD"$",8) failed
    ; with ?FORMULA TOO COMPLEX. Cold start runs JSR $E3BF (re-init BASIC RAM:
    ; rebuilds the stack, ZP pointers, and vectors), giving a clean machine.
    ;
    ; Trade-off: this resets BASIC fully (banner shown, any BASIC program in
    ; memory is cleared). That is the correct, safe contract for a SYS-launched
    ; tool that took over the machine.
.ifdef TARGET_C128
    ; Same contract on the C128: put the F-key table back, bank BASIC ROM in
    ; (our code here is below $4000, RAM in every map, so the switch is safe
    ; mid-routine) and take BASIC 7.0's cold start. Not the reset vector: a
    ; hardware-style reset would re-run the disk boot sequence, and once the
    ; disk carries a C128 boot sector that would relaunch the editor.
    jsr c128_restore_keys
    jsr c128_restore_mmu
    lda #C128_BOOT_FLAG_QUIT       ; tell the boot sector not to relaunch us
    sta C128_BOOT_FLAG
    lda #C128_CFG_BASIC
    sta C128_MMU_CR
    jmp C128_BASIC_COLD
.else
    jmp $E394                       ; BASIC cold start (per ($A000) in this ROM)
.endif

; ============================================================================
; move_begin — preamble shared by all cursor-movement keys.
; Snapshots the viewport origin (for scroll detection in the @moved fast path)
; and erases the cursor at its CURRENT cell BEFORE the move routine changes
; CURSOR_ROW/COL, so the no-scroll fast path leaves no stale highlight behind.
; Clobbers A, X, Y (erase_cursor), TXT_PTR.
; ============================================================================
move_begin:
    lda TOP_LINE
    sta FP_TOP_SAVE
    lda TOP_LINE+1
    sta FP_TOP_SAVE+1
    lda LEFT_COL
    sta FP_LEFT_SAVE
    jmp erase_cursor               ; tail-call: erases old cell, then rts

; ============================================================================
; do_new_file — CTRL+N handler: clear buffer, optionally saving first.
;
; If dirty: prompt "SAVE BEFORE NEW (Y/N)?". Y=save then new, N=new without
; saving, STOP=cancel.
; Resets gap buffer, cursor, viewport, IS_DIRTY, IS_BASIC, IS_NEW_FILE,
; and FNAME_LEN so the save prompt starts blank next time.
; ============================================================================

do_new_file:
    lda IS_DIRTY
    beq @clear
    lda #<new_dirty_text
    ldx #>new_dirty_text
    jsr dirty_prompt            ; C=1 → cancelled (STOP, or the save didn't happen)
    bcs @done
@clear:
    jsr new_file_reset
    jsr ensure_cursor_visible
    jsr render_viewport
    jsr draw_cursor
    jsr modal_exit              ; restore idle status bar (render_status)
@done:
    rts

; ============================================================================
; new_file_reset — make the document an empty, unnamed, clean new file.
; State only: the caller redraws.  Also where a load ends up when the file
; turned out to be unusable after the old buffer was already overwritten.
; Clobbers: A, X.
; ============================================================================

new_file_reset:
    ; Reset gap buffer to empty
    ldx #<work_buf
    lda #>work_buf
    jsr gap_at_xa
    ; Reset viewport and cursor
    lda #<work_buf
    sta TOP_LINE
    lda #>work_buf
    sta TOP_LINE+1
    lda #0
    sta LEFT_COL
    sta CURSOR_ROW
    sta CURSOR_COL
    ; Reset file state
    sta IS_DIRTY
    sta FNAME_LEN               ; blank filename for next save prompt
    lda #$FF
    sta IS_NEW_FILE
    sta IS_BASIC
    rts

new_dirty_text:
    ; "SAVE BEFORE NEW (Y/N)?" in screen codes
    .byte $13,$01,$16,$05,$20,$02,$05,$06,$0F,$12,$05,$20,$0E,$05,$17
    .byte $20,$28,$19,$2F,$0E,$29,$3F, 0

; ============================================================================
; quit_dirty_prompt — "SAVE BEFORE QUIT (Y/N)?" on status bar.
; Returns C=0 to proceed with the quit, C=1 to cancel (see dirty_prompt).
; ============================================================================

quit_dirty_prompt:
    lda #<quit_dirty_text
    ldx #>quit_dirty_text
    jmp dirty_prompt

quit_dirty_text:
    ; "SAVE BEFORE QUIT (Y/N)?" in screen codes
    .byte $13,$01,$16,$05,$20,$02,$05,$06,$0F,$12,$05,$20,$11,$15,$09,$14
    .byte $20,$28,$19,$2F,$0E,$29,$3F, 0

; ============================================================================
; load_dirty_check — F3/F6 guard: ask before a load discards unsaved changes.
; Returns C=0 to go ahead with the load, C=1 if the user cancelled.
; ============================================================================

load_dirty_check:
    lda IS_DIRTY
    beq @clean
    lda #<load_dirty_text
    ldx #>load_dirty_text
    jmp dirty_prompt
@clean:
    clc
    rts

load_dirty_text:
    ; "SAVE BEFORE LOAD (Y/N)?" in screen codes
    .byte $13,$01,$16,$05,$20,$02,$05,$06,$0F,$12,$05,$20,$0C,$0F,$01,$04
    .byte $20,$28,$19,$2F,$0E,$29,$3F, 0

; ============================================================================
; dirty_prompt — "SAVE BEFORE xxx (Y/N)?" modal shared by new, load and quit.
;
; Entry: A/X = lo/hi of the prompt text (screen codes, modal_draw_text format).
; Y:    calls do_save_file. Returns C=0 if the write succeeded; C=1 if the
;       save was cancelled or failed (do_save_file leaves IS_DIRTY set then).
; N:    returns C=0 — proceed, discarding the changes.
; STOP: returns C=1 — cancel; the idle status bar is restored via modal_exit.
; Clobbers: A, X, Y.
; ============================================================================

dirty_prompt:
    jsr modal_draw_text             ; reverse-video alert bar
@wait:
    jsr GETIN
    beq @wait
    cmp #PET_STOP
    beq @cancel
    cmp #'Y'
    beq @save
    cmp #'y'
    beq @save
    cmp #'N'
    beq @proceed
    cmp #'n'
    beq @proceed
    jmp @wait
@save:
    jsr do_save_file                ; clears IS_DIRTY only on a successful write
    lda IS_DIRTY
    bne @cancel                     ; save cancelled or failed: keep editing
@proceed:
    clc
    rts
@cancel:
    jsr modal_exit                  ; restore idle status bar (caller returns to editor)
    sec
    rts

; ============================================================================
; init_settings — write compiled-in defaults into the SETTING_* BSS bytes.
; Called on both cold and warm start before load_settings overlays from disk.
; ============================================================================

init_settings:
    ; Remember the drive we were loaded from (still in FA: nothing has done
    ; I/O since): the modules live on the program disk, wherever it is.
    lda FA
    cmp #8
    bcc @fa_bad
    cmp #31
    bcc :+
@fa_bad:
    lda #8                         ; tape, screen, or garbage: assume drive 8
:   sta PROG_DRIVE
    lda #DEFAULT_BORDER_COLOR
    sta SETTING_BORDER
    lda #DEFAULT_BG_COLOR
    sta SETTING_BG
    lda #DEFAULT_FG_COLOR
    sta SETTING_FG
    lda #1                         ; cursor blink on by default
    sta SETTING_BLINK
    lda PROG_DRIVE                 ; data drive defaults to the program drive,
    cmp #12                        ; if Settings can show it (8-11)
    bcc :+
    lda #8
:   sta SETTING_DRIVE
    lda #0
    sta FNAME_LEN
    sta IS_BASIC
    sta IS_DIRTY
    lda #$FF
    sta IS_NEW_FILE   ; new editor session starts with a new file
    rts

; ============================================================================
; load_settings — future: read petproject.cfg from disk and populate
; SETTING_* bytes. Currently a no-op stub.
;
; Implementation notes for when this is wired up:
;   - Use SETTING_DRIVE to open the file (drive may have been changed last
;     session, but we don't know it yet — always load cfg from drive 8).
;   - File format TBD; simplest is fixed-offset binary record matching the
;     SETTING_* layout so it can be read with a single sequential read.
;   - If file not found (ST=$42 after OPEN), silently return — defaults stand.
;   - Call apply_colors after returning so any stored colors take effect.
; ============================================================================

load_settings:
    rts                            ; stub — remove this rts when implemented

; ============================================================================
; save_settings — future: write SETTING_* bytes to petproject.cfg on disk.
; Currently a no-op stub.
;
; Implementation notes:
;   - Always save to drive 8 (so cfg is findable on cold boot before we
;     know the user's preferred drive).
;   - Write SETTING_DRIVE, SETTING_BORDER, SETTING_BG, SETTING_FG,
;     SETTING_BLINK as a fixed binary record (5 bytes).
;   - Call from settings popover on close (only if settings changed).
; ============================================================================

save_settings:
    rts                            ; stub — remove this rts when implemented

; ============================================================================
; apply_colors — push SETTING_BORDER / SETTING_BG / SETTING_FG to hardware.
; Call after changing any color setting to make it take effect immediately.
; ============================================================================

apply_colors:
    jsr apply_vic_colors
    ; Repaint color RAM with SETTING_FG (leaves status row alone).
    ; We write all 1000 bytes; the status row gets overwritten but
    ; render_status repaints it white afterward.
    lda SETTING_FG
.ifndef TARGET_C128
    ; Also make it the Kernal's current text color. The editor paints color
    ; RAM itself, but a script's PRINT output (and the CLR/HOME that MODSCR
    ; does before the run) uses $0286, which otherwise keeps whatever the
    ; KERNAL booted with. A custom KERNAL that boots black-on-white would
    ; then print black text on the editor's black background.
    sta KERNAL_TEXT_COLOR
.endif
    ldx #0
@color_loop:
    sta COLOR+$000,x
    sta COLOR+$100,x
    sta COLOR+$200,x
    sta COLOR+$300,x
    inx
    bne @color_loop
    rts

; apply_vic_colors — border and background only. Clobbers A.
apply_vic_colors:
    lda SETTING_BORDER
    sta VIC_BORDER
    lda SETTING_BG
    sta VIC_BG
    rts

; ============================================================================
; setup_screen — clear screen, set color RAM, init gap buffer with test content
; ============================================================================

setup_screen:
    ; Clear screen, empty gap, TOP_LINE/LEFT_COL/IS_BASIC — same as blank
    jsr setup_screen_blank

    ; Copy test content into work_buf.
    lda #<test_buffer
    sta TXT_PTR
    lda #>test_buffer
    sta TXT_PTR+1
    lda #<work_buf
    sta BUF_PTR
    lda #>work_buf
    sta BUF_PTR+1
@copy:
    lda TXT_PTR
    cmp #<buffer_end
    bne @do_byte
    lda TXT_PTR+1
    cmp #>buffer_end
    beq @copy_done
@do_byte:
    ldy #0
    lda (TXT_PTR),y
    sta (BUF_PTR),y
    inc TXT_PTR
    bne :+
    inc TXT_PTR+1
:   inc BUF_PTR
    bne @copy
    inc BUF_PTR+1
    jmp @copy
@copy_done:
    jmp gap_at_buf_ptr      ; GAP_START = BUF_PTR (tail call)

; ============================================================================
; setup_screen_blank — like setup_screen but initialises an empty gap buffer.
; Used on warm start before (optionally) loading a source file.
; ============================================================================

setup_screen_blank:
    ldx #0
    lda #SCR_SPACE
@clr:
    sta SCREEN+$000,x
    sta SCREEN+$100,x
    sta SCREEN+$200,x
    sta SCREEN+$300,x
    inx
    bne @clr

    ldx #<work_buf
    lda #>work_buf
    jsr gap_at_xa

    lda #<work_buf
    sta TOP_LINE
    lda #>work_buf
    sta TOP_LINE+1
    lda #0
    sta LEFT_COL
    lda #$FF
    sta IS_BASIC            ; test buffer is BASIC - colorize on launch
    rts

; ============================================================================
; modal_draw_text — paint the entire status row as a reverse-video alert bar.
;
; Used by every modal prompt (CTRL+N "save before new", quit confirm, etc.)
; so a blocking prompt is visually unmistakable from the idle status line.
;
; Entry:  A = lo byte, X = hi byte of a NUL-terminated *screen-code* string
;             (raw screen codes, NOT PETSCII — same format as new_dirty_text).
; Exit:   Whole status row painted: string chars + trailing fill, all in
;             reverse video, color MODAL_BAR_COLOR. A, X, Y clobbered.
;
; Pair with modal_exit (calls render_status) when the prompt is dismissed.
;
; Cursor parking hook: if you later want the editor's block cursor moved onto
; the prompt, do it in the caller after this returns — this routine owns the
; row's screen/color RAM only, not CURSOR_ROW/COL.
; ============================================================================
modal_draw_text:
    sta TXT_PTR
    stx TXT_PTR+1
    ldy #0
@mdt_str:
    lda (TXT_PTR),y
    beq @mdt_fill                 ; NUL -> fill remainder of the row
    ora #SCR_REVERSE              ; reverse video for the alert bar
    sta STATUS_ROW,y
    lda #MODAL_BAR_COLOR
    sta COLOR,y
    iny
    cpy #COLS
    bne @mdt_str
    rts                           ; string filled the whole row exactly
@mdt_fill:
    ; Remainder of the row: reversed space = solid color block.
    cpy #COLS
    beq @mdt_done
    lda #SCR_SPACE | SCR_REVERSE
    sta STATUS_ROW,y
    lda #MODAL_BAR_COLOR
    sta COLOR,y
    iny
    bne @mdt_fill                 ; Y < 40, always taken
@mdt_done:
    rts

; ============================================================================
; modal_exit — dismiss a modal prompt and restore the idle status bar.
; Single choke point so the restore (and any future cursor un-park) lives in
; one place. Clobbers A, X (via render_status).
; ============================================================================
modal_exit:                       ; same routine: repaints the whole status row
render_status:
    ldx #0
@loop:
    cpx #COLS                      ; never write past the 40-column row, even if
    beq @done                      ; status_text is too long (clamps overflow)
    lda status_text,x
    beq @pad
    jsr lookup_screen
    sta STATUS_ROW,x
    lda #DEFAULT_STATUS_COLOR
    sta COLOR,x
    inx
    bne @loop                      ; X < 40 always, so this is just "loop"
@pad:
    ; Blank the rest of the status row
    lda #SCR_SPACE
@pad_loop:
    cpx #COLS
    bcs @done                      ; stop at or past COLS (bcs, not beq: if X
    sta STATUS_ROW,x               ; somehow entered >= COLS we still terminate)
    lda #DEFAULT_STATUS_COLOR
    sta COLOR,x
    lda #SCR_SPACE
    inx
    bne @pad_loop
@done:
    rts

status_text:
    ; Must fit in COLS (40) columns. render_status now clamps overflow, but
    ; keep it short so nothing spills onto content row 1.
    .byte "f3=load f5=save f6=src f7=quit f8=mod", 0

; Add the load/save routines
.include "loadsave.asm"

; ============================================================================
; Settings popover — F1
;
; Layout (screen rows 2–11, cols 1–38):
;
;  row 2:  +------------------------------------+
;  row 3:  | petproject settings    f1=close   |
;  row 4:  |                                    |
;  row 5:  |  drive:        [  8]  < >          |
;  row 6:  |  border:       [  6]  < >   ##     |
;  row 7:  |  background:   [  0]  < >   ##     |
;  row 8:  |  text color:   [ 14]  < >   ##     |
;  row 9:  |  cursor blink: [ on]  < >          |
;  row 10: |                                    |
;  row 11: +------------------------------------+
;
; SETTINGS_ROW selects the highlighted row (0=drive .. 4=blink).
; Left/right arrows change the value with wraparound.
; Up/down arrows move between rows.
; F1 or RUN/STOP closes. Changes apply live and are saved on close.
;
; Screen-writing helpers use SCREEN_PTR as a screen RAM pointer and
; TMP as scratch — safe since no editor operations run while open.
; ============================================================================

; Row indices
SET_ROW_DRIVE  = 0
SET_ROW_BORDER = 1
SET_ROW_BG     = 2
SET_ROW_FG     = 3
SET_ROW_BLINK  = 4
SET_ROW_MAX    = 4                 ; highest valid row index

; Popover screen geometry (all 0-based, row 0 = status bar)
POP_TOP        = 2                 ; first row of popover box
POP_LEFT       = 0                 ; left edge column (bar at col 0)
POP_WIDTH      = 38                ; inner width (cols 1-38, right bar at col 39)
POP_INNER_LEFT = 1                 ; left edge of text inside box

; Color RAM color for popover chrome vs highlighted row
POP_CHROME_CLR = $0B               ; dark grey  — box lines, labels
POP_HILITE_CLR = $01               ; white      — selected row
POP_VALUE_CLR  = $03               ; cyan       — value fields
POP_SWATCH_COL = 32                ; screen column of color swatch (2 chars)

; ============================================================================
; do_settings_popover — entry point, called from main_loop F1 handler
; ============================================================================
do_settings_popover:
    lda #0
    sta SETTINGS_ROW               ; start on first row

    jsr settings_draw_all

    ; Flush keyboard buffer — without this, the F1 that opened the popover
    ; is still in the buffer and immediately closes it again.
@flush:
    jsr GETIN
    bne @flush

@pop_loop:
    jsr GETIN
    beq @pop_loop

    cmp #KEY_F1
    beq @pop_close
    cmp #PET_STOP
    beq @pop_close

    cmp #KEY_CRSR_UP
    bne @try_pop_dn
    jsr settings_row_up
    jmp @pop_redraw
@try_pop_dn:
    cmp #KEY_CRSR_DN
    bne @try_pop_lt
    jsr settings_row_down
    jmp @pop_redraw
@try_pop_lt:
    cmp #KEY_CRSR_LT
    bne @try_pop_rt
    jsr settings_dec
    jmp @pop_changed
@try_pop_rt:
    cmp #KEY_CRSR_RT
    bne @pop_loop
    jsr settings_inc
    ; fall through

@pop_changed:
    ; Live preview of the value that just changed. Border and background
    ; are VIC registers. Only a new text color needs color RAM repainted —
    ; doing that on every key (cursor up/down included) made the whole
    ; screen flash and dropped the syntax colors behind the popover.
    jsr apply_vic_colors
    lda SETTINGS_ROW
    cmp #SET_ROW_FG
    bne @pop_redraw
    jsr apply_colors
@pop_redraw:
    jsr settings_draw_all          ; redraw popover (apply_colors wipes swatches)
    jmp @pop_loop

@pop_close:
    jsr save_settings              ; persist (no-op stub until cfg implemented)
    ; Restore the editor display
    jsr apply_colors
    jsr render_status
    jsr render_viewport
    jsr draw_cursor
    rts

; ============================================================================
; settings_row_up / settings_row_down — move selected row with wraparound
; ============================================================================
settings_row_up:
    lda SETTINGS_ROW
    beq @wrap_bottom
    dec SETTINGS_ROW
    rts
@wrap_bottom:
    lda #SET_ROW_MAX
    sta SETTINGS_ROW
    rts

settings_row_down:
    lda SETTINGS_ROW
    cmp #SET_ROW_MAX
    beq @wrap_top
    inc SETTINGS_ROW
    rts
@wrap_top:
    lda #0
    sta SETTINGS_ROW
    rts

; ============================================================================
; settings_inc / settings_dec — change value of current row with wraparound.
; Each row knows its own min/max via X-indexed dispatch.
; ============================================================================

; Min/max tables indexed by SETTINGS_ROW
settings_min_tab: .byte 8,  0,  0,  0,  0   ; drive=8-11, colors=0-15, blink=0-1
settings_max_tab: .byte 11, 15, 15, 15, 1

settings_inc:
    ldx SETTINGS_ROW
    lda SETTING_DRIVE,x            ; A = current value
    clc
    adc #1
    cmp settings_max_tab,x
    bcc @store                     ; still within max
    beq @store
    lda settings_min_tab,x         ; wrapped past max — go to min
@store:
    sta SETTING_DRIVE,x
    rts

settings_dec:
    ldx SETTINGS_ROW
    lda SETTING_DRIVE,x
    cmp settings_min_tab,x
    beq @wrap_to_max
    sec
    sbc #1
    bcs @store                     ; (always: the value was above the minimum)
@wrap_to_max:
    lda settings_max_tab,x
@store:
    sta SETTING_DRIVE,x
    rts

; ============================================================================
; settings_draw_all — redraw the entire popover.
; ============================================================================
settings_draw_all:
    jsr settings_draw_box
    jsr settings_draw_title

    ldx #SET_ROW_DRIVE
@draw_loop:
    stx SETTINGS_ROW_TMP
    txa
    jsr settings_draw_row
    ldx SETTINGS_ROW_TMP
    inx
    cpx #(SET_ROW_MAX + 1)
    bne @draw_loop
    rts

; ============================================================================
; settings_draw_box — draw the PETSCII box outline
; Uses screen rows POP_TOP..POP_TOP+9, cols POP_LEFT..POP_LEFT+POP_WIDTH+1
;
; PETSCII box chars (screen codes):
;   top-left=$70  top-right=$6E  bot-left=$6D  bot-right=$7D
;   horiz=$40     vert=$5D
; ============================================================================
settings_draw_box:
    ; --- top border (row POP_TOP) ---
    lda #POP_TOP
    jsr pop_row_ptr                ; SCREEN_PTR = screen addr of row start + POP_LEFT

    ldy #POP_LEFT
    lda #$70                       ; top-left corner
    sta (SCREEN_PTR),y
    iny
@top_line:
    cpy #(POP_LEFT + POP_WIDTH + 1)
    beq @top_right
    lda #$40                       ; horizontal bar
    sta (SCREEN_PTR),y
    iny
    bne @top_line
@top_right:
    lda #$6E                       ; top-right corner
    sta (SCREEN_PTR),y

    ; color the top border row
    lda #POP_TOP
    jsr pop_color_row

    ; --- side borders (rows POP_TOP+1 .. POP_TOP+8) ---
    lda #(POP_TOP + 1)
    sta POP_ROW_CTR
@side_loop:
    lda POP_ROW_CTR
    cmp #(POP_TOP + 9)
    beq @bottom_border
    jsr pop_row_ptr
    ldy #POP_LEFT
    lda #$5D                       ; vertical bar left
    sta (SCREEN_PTR),y
    ldy #(POP_LEFT + POP_WIDTH + 1)
    sta (SCREEN_PTR),y               ; vertical bar right

    lda POP_ROW_CTR
    jsr pop_color_row

    inc POP_ROW_CTR
    jmp @side_loop

@bottom_border:
    ; --- bottom border (row POP_TOP+9) ---
    lda #(POP_TOP + 9)
    jsr pop_row_ptr
    ldy #POP_LEFT
    lda #$6D                       ; bottom-left corner
    sta (SCREEN_PTR),y
    iny
@bot_line:
    cpy #(POP_LEFT + POP_WIDTH + 1)
    beq @bot_right
    lda #$40
    sta (SCREEN_PTR),y
    iny
    bne @bot_line
@bot_right:
    lda #$7D                       ; bottom-right corner
    sta (SCREEN_PTR),y

    lda #(POP_TOP + 9)
    jsr pop_color_row

    ; Blank the two inner padding rows (rows POP_TOP+1 and POP_TOP+8)
    lda #(POP_TOP + 1)
    jsr pop_clear_inner
    lda #(POP_TOP + 8)
    jsr pop_clear_inner
    rts

; ============================================================================
; settings_draw_title — draw header text on row POP_TOP+2
; ============================================================================
settings_draw_title:
    lda #(POP_TOP + 2)
    jsr pop_row_ptr
    ldy #POP_INNER_LEFT
    ldx #0
@loop:
    lda a:pop_title_text,x
    beq @done
    sta (SCREEN_PTR),y
    iny
    inx
    bne @loop
@done:
    ; Color title row all white
    lda #(POP_TOP + 2)
    jsr pop_color_row_white
    rts

pop_title_text:
    ; "PETPROJECT SETTINGS   F1=CLOSE" in C64 screen codes
    ; Uppercase letters: A=$01 B=$02 ... Z=$1A
    ; Space=$20, digits same as ASCII, '='=$3D
    .byte $10,$05,$14,$10,$12,$0F,$0A,$05,$03,$14  ; "PETPROJECT"
    .byte $20                                       ; space
    .byte $13,$05,$14,$14,$09,$0E,$07,$13           ; "SETTINGS"
    .byte $20,$20,$20                               ; padding
    .byte $06,$31,$3D,$03,$0C,$0F,$13,$05           ; "F1=CLOSE"
    .byte 0

; ============================================================================
; settings_draw_row — draw one settings row. A = row index (0..4).
; Screen row = POP_TOP + 3 + A (so rows 5..9 of the box).
; ============================================================================
settings_draw_row:
    pha                            ; save row index

    ; Compute screen row number: POP_TOP + 3 + row_index
    clc
    adc #(POP_TOP + 3)
    sta POP_ROW_TMP                ; remember for color pass

    jsr pop_row_ptr                ; SCREEN_PTR = screen addr of this row

    ; Clear inner content of this row (cols POP_INNER_LEFT..POP_LEFT+POP_WIDTH)
    ldy #POP_INNER_LEFT
    lda #$20                       ; screen space
@clr:
    cpy #(POP_LEFT + POP_WIDTH + 1)
    beq @clr_done
    sta (SCREEN_PTR),y
    iny
    bne @clr
@clr_done:

    pla                            ; restore row index
    tax                            ; X = row index for label/value lookups

    ; Write label
    ldy #POP_INNER_LEFT
    jsr settings_write_label       ; writes label at (SCREEN_PTR),Y; Y advances

    ; Write value field "[ xx]" at fixed column 16
    ldy #16
    lda #$5B                       ; "[" screen code
    sta (SCREEN_PTR),y
    iny
    lda #$20
    sta (SCREEN_PTR),y               ; leading space
    iny

    ; Get the current value and render it
    lda SETTING_DRIVE,x            ; A = value, X still = row index

    cpx #SET_ROW_BLINK
    beq @render_blink

    ; Numeric value: render up to 2 digits
    cmp #10
    bcs @two_digits
    pha                            ; single digit — save value
    lda #$20                       ; pad with space
    sta (SCREEN_PTR),y
    iny
    pla
    jsr digit_to_screen            ; convert ones digit
    sta (SCREEN_PTR),y
    iny
    jmp @close_bracket
@two_digits:
    pha
    ; tens digit
    lda #0
    sta TMP
@div10:
    pla
    sec
    sbc #10
    bcc @div_done
    inc TMP
    pha
    jmp @div10
@div_done:
    clc
    adc #10                        ; restore remainder
    pha
    lda TMP
    jsr digit_to_screen
    sta (SCREEN_PTR),y
    iny
    pla
    jsr digit_to_screen
    sta (SCREEN_PTR),y
    iny
    jmp @close_bracket

@render_blink:
    ; BUG FIX: Z flag is STALE here — we arrived via "beq @render_blink" which
    ; only branches when Z=1, so Z is always 1 on entry regardless of A.
    ; Re-test A explicitly before branching on the blink value.
    cmp #0
    beq @blink_off
    ; " ON" — 3-char field: back up to col 17 to fill the leading-space slot too
    dey                            ; back to col 17 (leading space position)
    lda #$20                       ; ' '
    sta (SCREEN_PTR),y
    iny
    lda #$0F                       ; 'O'
    sta (SCREEN_PTR),y
    iny
    lda #$0E                       ; 'N'
    sta (SCREEN_PTR),y
    iny
    jmp @close_bracket
@blink_off:
    ; "OFF" — 3-char field: back up to col 17
    dey                            ; back to col 17
    lda #$0F                       ; 'O'
    sta (SCREEN_PTR),y
    iny
    lda #$06                       ; 'F'
    sta (SCREEN_PTR),y
    iny
    lda #$06                       ; 'F'
    sta (SCREEN_PTR),y
    iny

@close_bracket:
    lda #$5D                       ; "]" screen code
    sta (SCREEN_PTR),y

    ; Write "  < >" at cols 22-26
    ldy #22
    lda #$20
    sta (SCREEN_PTR),y
    iny
    lda #$20
    sta (SCREEN_PTR),y
    iny
    lda #$3C                       ; '<'
    sta (SCREEN_PTR),y
    iny
    lda #$20
    sta (SCREEN_PTR),y
    iny
    lda #$3E                       ; '>'
    sta (SCREEN_PTR),y

    ; Draw color swatch for color rows (border, bg, fg = rows 1, 2, 3)
    txa                            ; X = row index
    cmp #SET_ROW_BORDER
    beq @draw_swatch
    cmp #SET_ROW_BG
    beq @draw_swatch
    cmp #SET_ROW_FG
    bne @color_row

@draw_swatch:
    ; Write two solid block chars ($A0 screen code) at POP_SWATCH_COL.
    ; BUG FIX: do NOT write swatch color RAM here — @color_row calls
    ; pop_color_row / pop_color_row_white which floods all 40 color cells
    ; and would immediately overwrite whatever we set.  The swatch color
    ; repaint is deferred to @paint_swatch, after the full-row paint.
    ldy #POP_SWATCH_COL
    lda #$A0
    sta (SCREEN_PTR),y
    iny
    sta (SCREEN_PTR),y
    ; SCREEN_PTR still on screen RAM — no restoration step needed.

@color_row:
    ; Highlight selected row white, others chrome.
    ldx SETTINGS_ROW
    txa
    clc
    adc #(POP_TOP + 3)             ; A = screen row of selected settings row
    cmp POP_ROW_TMP
    bne @paint_chrome
    lda POP_ROW_TMP
    jsr pop_color_row_white
    jmp @paint_swatch
@paint_chrome:
    lda POP_ROW_TMP
    jsr pop_color_row
    ; fall through

@paint_swatch:
    ; Repaint the two swatch color RAM cells NOW, after the full-row paint.
    ; Recover the drawn-row index from POP_ROW_TMP — no extra scratch var needed.
    lda POP_ROW_TMP
    sec
    sbc #(POP_TOP + 3)
    tax                            ; X = row index (0-4)
    cpx #SET_ROW_BORDER
    beq @do_swatch
    cpx #SET_ROW_BG
    beq @do_swatch
    cpx #SET_ROW_FG
    bne @no_swatch
@do_swatch:
    stx SAVED_X                    ; pop_color_ptr clobbers X
    lda POP_ROW_TMP
    jsr pop_color_ptr              ; SCREEN_PTR = color RAM for this row
    ldx SAVED_X
    ldy #POP_SWATCH_COL
    lda SETTING_DRIVE,x            ; A = color index for row X
    sta (SCREEN_PTR),y
    iny
    sta (SCREEN_PTR),y
@no_swatch:
    rts

; ============================================================================
; settings_write_label — write label for row index X to SCREEN_PTR row.
; Label bytes are screen codes, zero-terminated, pre-padded to 14 chars.
; Uses TMP as label data pointer; POP_LBL_IDX as byte index into label.
; SCREEN_PTR must already point to the screen row start.
; ============================================================================
settings_write_label:
    ; Load label pointer for row X (sequential tables, index directly).
    ; X is not touched, so the row index survives for the caller.
    lda pop_label_lo,x
    sta TMP
    lda pop_label_hi,x
    sta TMP+1

    ldy #0
    sty POP_LBL_IDX                ; label byte index starts at 0
@lbl_loop:
    ldy POP_LBL_IDX
    lda (TMP),y                    ; read next label byte
    beq @lbl_done                  ; zero terminator = done
    pha                            ; save char
    lda POP_LBL_IDX
    clc
    adc #POP_INNER_LEFT            ; screen column = label_index + POP_INNER_LEFT
    tay                            ; Y = screen column offset into row
    pla
    sta (SCREEN_PTR),y
    inc POP_LBL_IDX
    jmp @lbl_loop
@lbl_done:
    rts

; ============================================================================
; pop_row_ptr — set SCREEN_PTR to screen RAM start of row A.
; Row 0 = $0400, each row = 40 bytes. Uses 16-bit TMP for multiply.
; Clobbers A, X. Does NOT preserve X — callers must save if needed.
; ============================================================================
pop_row_ptr:
    ; SCREEN_PTR = SCREEN + (A * 40), via the shared row-offset table
    tax                            ; X = row number
    lda row40_lo,x
    clc
    adc #<SCREEN
    sta SCREEN_PTR
    lda row40_hi,x
    adc #>SCREEN
    sta SCREEN_PTR+1
    rts

; ============================================================================
; pop_color_ptr — set SCREEN_PTR to color RAM start of row A.
; Clobbers A, X. Does NOT preserve X — callers must save if needed.
; ============================================================================
pop_color_ptr:
    ; SCREEN_PTR = COLOR + (A * 40), via the shared row-offset table
    tax                            ; X = row number
    lda row40_lo,x
    clc
    adc #<COLOR
    sta SCREEN_PTR
    lda row40_hi,x
    adc #>COLOR
    sta SCREEN_PTR+1
    rts

; ============================================================================
; pop_color_row       — paint entire row A's color RAM with POP_CHROME_CLR
; pop_color_row_white — the same with POP_HILITE_CLR
; Clobbers A, X, Y.
; ============================================================================
pop_color_row:
    jsr pop_color_ptr
    lda #POP_CHROME_CLR
    bne pop_fill_row               ; (always)
pop_color_row_white:
    jsr pop_color_ptr
    lda #POP_HILITE_CLR
pop_fill_row:
    ldy #COLS - 1
@loop:
    sta (SCREEN_PTR),y
    dey
    bpl @loop
    rts
.assert POP_CHROME_CLR <> 0, error, "pop_color_row branches on a non-zero color"

; ============================================================================
; pop_clear_inner — clear the inner content of row A (fill with spaces)
; ============================================================================
pop_clear_inner:
    jsr pop_row_ptr
    ldy #POP_INNER_LEFT
    lda #$20
@loop:
    cpy #(POP_LEFT + POP_WIDTH + 1)
    beq @done
    sta (SCREEN_PTR),y
    iny
    bne @loop
@done:
    rts

; ============================================================================
; digit_to_screen — convert single digit value in A (0–9) to screen code.
; Screen codes for digits: '0'=$30, '1'=$31 ... '9'=$39 (same as PETSCII).
; ============================================================================
digit_to_screen:
    clc
    adc #$30
    rts

; ============================================================================
; Label data for settings rows — stored as screen codes, zero-terminated,
; right-padded to 14 chars with spaces so value field lands at fixed column.
;
; Screen code map (uppercase PETSCII in lowercase chars):
;   a-z map to $41-$5A in screen RAM
;   space = $20  colon = $3A
; ============================================================================

; Label pointer tables (lo/hi byte pairs, indexed by row*2)
pop_label_lo:
    .byte <pop_lbl_drive, <pop_lbl_border, <pop_lbl_bg, <pop_lbl_fg, <pop_lbl_blink
pop_label_hi:
    .byte >pop_lbl_drive, >pop_lbl_border, >pop_lbl_bg, >pop_lbl_fg, >pop_lbl_blink

; Labels as screen codes. Uppercase letters in screen RAM = $01-$1A.
; Space=$20, colon=$3A.
; Each label is exactly 14 chars (padded with spaces) then zero.
pop_lbl_drive:
    .byte $04,$12,$09,$16,$05,$3A,$20,$20,$20,$20,$20,$20,$20,$20, 0  ; "drive:        "
pop_lbl_border:
    .byte $02,$0F,$12,$04,$05,$12,$3A,$20,$20,$20,$20,$20,$20,$20, 0  ; "border:       "
pop_lbl_bg:
    .byte $02,$01,$03,$0B,$07,$12,$0F,$15,$0E,$04,$3A,$20,$20,$20, 0  ; "background:   "
pop_lbl_fg:
    .byte $14,$05,$18,$14,$20,$03,$0F,$0C,$0F,$12,$3A,$20,$20,$20, 0  ; "text color:   "
pop_lbl_blink:
    .byte $03,$15,$12,$13,$0F,$12,$20,$02,$0C,$09,$0E,$0B,$3A,$20, 0  ; "cursor blink: "


; Zero page borrowed while a row is drawn (none of it is live across a
; render: TXT_PTR and CLR_CTMP are scratch pointers, TMP a scratch pair).
ROW_END = TMP+1                    ; one past the last line column to draw
RV_SCR  = TXT_PTR                  ; screen row pointer, biased by -LEFT_COL
RV_CLR  = CLR_CTMP                 ; color row pointer, biased the same way
.assert <(COLOR - SCREEN) = 0, error, "row blit assumes color RAM is whole pages above screen RAM"

.include "colorize.asm"

; ============================================================================
; Row rendering
;
; A row is drawn in three passes over a flat copy of its line, instead of
; walking the gap buffer a character at a time through subroutines:
;   fetch_line     copies the line (gap-aware) into LINE_BUF and leaves
;                  BUF_PTR on the start of the next line
;   colorize_line  (colorize.asm) fills COLOR_BUF, one color per column
;   the blit below writes the visible columns to screen and color RAM
; That is about 110 cycles per visible character where the old walk spent
; about 350.
;
; Columns past LINE_MAX are not drawn: CURSOR_COL and LEFT_COL are one
; byte each, so the editor could never show them properly anyway.
; ============================================================================

LINE_MAX = 255                     ; columns kept per line (see fetch_line)

; ============================================================================
; render_cursor_row — repaint ONLY the row the cursor is on.
;
; Used as a fast path after an edit that changes nothing but the cursor's
; line and does not scroll the viewport (a printable insert, or a DEL that
; does not join two lines).
;
; Requires CURSOR_ROW (0..23) to be current. Positions BUF_PTR at the cursor
; line's start and SCREEN_PTR at the target content row, then renders exactly
; one row by entering the shared row body with the row counter X=1.
; ============================================================================

render_cursor_row:
    jsr line_start_of_cursor       ; -> TXT_PTR = line start
    ldx CURSOR_ROW
    inx                            ; (content row N is screen row N+1)
    ldy #1                         ; render exactly one row
    ; fall through

; render_rows — draw Y rows, starting with the line at TXT_PTR on screen
; row X (1..24).
render_rows:
    lda TXT_PTR
    sta BUF_PTR
    lda TXT_PTR+1
    sta BUF_PTR+1
    jsr buf_ptr_warp               ; warp if line start sits at the gap
render_rows_at_buf:                ; ...the line at BUF_PTR, already warped
    lda row40_lo,x
    clc
    adc #<SCREEN
    sta SCREEN_PTR
    lda row40_hi,x
    adc #>SCREEN
    sta SCREEN_PTR+1
    tya
    tax
    jmp rv_row_loop

; ============================================================================
; render_cursor_rows — repaint the row above the cursor's and the cursor's
; own: the two lines a RETURN leaves where one was. The cursor must not be
; on the first line of the text, nor on content row 0.
; ============================================================================
render_cursor_rows:
    jsr line_start_of_cursor       ; TXT_PTR = just past the CR above
    lda TXT_PTR
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR                    ; onto that CR
    jsr line_start_back            ; TXT_PTR = start of the line it ends
    ldx CURSOR_ROW                 ; the content row above = this screen row
    ldy #2
    bne render_rows                ; (always)

; ============================================================================
; render_bottom_row — repaint the last content row, for a line that has
; just come into view there (rows moved up under the cursor). The cursor
; must be above that row.
; ============================================================================
render_bottom_row:
    lda GAP_END                    ; the text from the cursor on
    sta BUF_PTR
    lda GAP_END+1
    sta BUF_PTR+1
    lda #CONTENT_ROWS-1
    sec
    sbc CURSOR_ROW
    tax                            ; lines from the cursor's down to that row
    jsr skip_lines_fwd             ; BUF_PTR = its line, or the end of the text
    ldx #CONTENT_ROWS
    ldy #1
    bne render_rows_at_buf         ; (always)

; ============================================================================
; skip_lines_fwd — move BUF_PTR, which is in the text after the gap, past
; X line ends (X >= 1).
; Out: C=0, BUF_PTR = the first byte after the Xth CR (work_buf_end if the
;      text ends with it); or C=1, BUF_PTR = work_buf_end: the text ended
;      before that.
; The spare byte at work_buf_end gets a CR to stop the scan, so the loop
; tests nothing but the character.
; Clobbers A, X, Y.
; ============================================================================
skip_lines_fwd:
    lda #PET_CR
    sta work_buf_end
    ldy #0
@ch:
    lda (BUF_PTR),y
    iny
    bne :+
    inc BUF_PTR+1
:   cmp #PET_CR
    bne @ch
    tya                            ; BUF_PTR += Y: just past the CR
    clc
    adc BUF_PTR
    sta BUF_PTR
    bcc :+
    inc BUF_PTR+1
:   ldy #0
    lda BUF_PTR                    ; past work_buf_end? then it was the stop byte
    cmp #<(work_buf_end + 1)
    bne @real
    lda BUF_PTR+1
    cmp #>(work_buf_end + 1)
    bne @real
    lda #<work_buf_end
    sta BUF_PTR
    lda #>work_buf_end
    sta BUF_PTR+1
    sec
    rts
@real:
    dex
    bne @ch
    clc
    rts

; ============================================================================
; render_viewport — redraw rows 1..24 from TOP_LINE / LEFT_COL
; ============================================================================

render_viewport:
    lda TOP_LINE
    sta BUF_PTR
    lda TOP_LINE+1
    sta BUF_PTR+1
    jsr buf_ptr_warp

    lda #<CONTENT_TOP
    sta SCREEN_PTR
    lda #>CONTENT_TOP
    sta SCREEN_PTR+1

    ldx #CONTENT_ROWS              ; row counter, counts down

rv_row_loop:
    stx RV_ROWS
    jsr fetch_line                 ; LINE_BUF / LINE_LEN; BUF_PTR -> next line

    ; ROW_END = one past the last column worth looking at: the end of the
    ; line or the right edge of the window, whichever comes first.
    lda LEFT_COL
    clc
    adc #COLS
    bcs @to_line_end               ; window edge past column 255
    cmp LINE_LEN
    bcc @have_end
@to_line_end:
    lda LINE_LEN
@have_end:
    sta ROW_END
    ldy LEFT_COL
    cpy ROW_END
    bcs @pad                       ; the line ends left of the window

    jsr colorize_line              ; COLOR_BUF[0..ROW_END)

    ; ---- Blit columns LEFT_COL..ROW_END-1 ----
    ; Both row pointers are biased by -LEFT_COL so Y is the line column for
    ; LINE_BUF, COLOR_BUF and the two (zp),y stores alike. Color RAM is
    ; $D400 above screen RAM: same low byte.
    sec
    lda SCREEN_PTR
    sbc LEFT_COL
    sta RV_SCR
    sta RV_CLR
    lda SCREEN_PTR+1
    sbc #0
    sta RV_SCR+1
    clc
    adc #>(COLOR - SCREEN)
    sta RV_CLR+1

    ldy LEFT_COL
@blit:
    ldx LINE_BUF,y
    lda screen_lookup,x
    sta (RV_SCR),y
    lda COLOR_BUF,y
    sta (RV_CLR),y
    iny
    cpy ROW_END
    bne @blit

@pad:
    ; ---- Pad the rest of the row: spaces in the text color ----
    ; Y = line column where the text stopped (LEFT_COL if none was drawn).
    ; Back to window columns and the unbiased pointers: LEFT_COL+39 can
    ; be past 255.
    tya
    sec
    sbc LEFT_COL
    tay
    cpy #COLS
    bcs rv_next_row
    lda SCREEN_PTR+1
    clc
    adc #>(COLOR - SCREEN)
    sta CLR_PTR+1
    lda SCREEN_PTR
    sta CLR_PTR
    ldx SETTING_FG
@pad_loop:
    lda #SCR_SPACE
    sta (SCREEN_PTR),y
    txa
    sta (CLR_PTR),y
    iny
    cpy #COLS
    bne @pad_loop

rv_next_row:
    clc
    lda SCREEN_PTR
    adc #COLS
    sta SCREEN_PTR
    bcc :+
    inc SCREEN_PTR+1
:
    ldx RV_ROWS
    dex
    beq :+
    jmp rv_row_loop
:   rts

; ============================================================================
; scroll_text_up   — move content rows 1..23 up to rows 0..22
; scroll_text_down — move content rows 0..22 down to rows 1..23
; Screen and color RAM both. The row that is left stale (the last one going
; up, the first going down) is the caller's to draw. A line scrolled in by
; the cursor keys costs this copy and one row, about 35K cycles, instead
; of a full redraw.
; Clobbers A, X.
; ============================================================================

SCROLL_BYTES = (CONTENT_ROWS - 1) * COLS      ; 920: three pages and a bit

scroll_text_up:
    ; Ascending, a page at a time: the text moves down in memory, so each
    ; byte is read before the copy reaches it.
    .repeat 3, P
    ldx #0
:   lda CONTENT_TOP + COLS + P * 256,x
    sta CONTENT_TOP + P * 256,x
    lda CONTENT_TOP + COLS + (COLOR - SCREEN) + P * 256,x
    sta CONTENT_TOP + (COLOR - SCREEN) + P * 256,x
    inx
    bne :-
    .endrepeat
:   lda CONTENT_TOP + COLS + 768,x
    sta CONTENT_TOP + 768,x
    lda CONTENT_TOP + COLS + (COLOR - SCREEN) + 768,x
    sta CONTENT_TOP + (COLOR - SCREEN) + 768,x
    inx
    cpx #<(SCROLL_BYTES - 768)
    bne :-
    rts

scroll_text_down:
    ; Descending, from the last byte: the text moves up in memory.
    ldx #<(SCROLL_BYTES - 768)
:   lda CONTENT_TOP + 768 - 1,x
    sta CONTENT_TOP + COLS + 768 - 1,x
    lda CONTENT_TOP + (COLOR - SCREEN) + 768 - 1,x
    sta CONTENT_TOP + COLS + (COLOR - SCREEN) + 768 - 1,x
    dex
    bne :-
    .repeat 3, P
:   dex                            ; X = $FF .. $00
    lda CONTENT_TOP + (2 - P) * 256,x
    sta CONTENT_TOP + COLS + (2 - P) * 256,x
    lda CONTENT_TOP + (COLOR - SCREEN) + (2 - P) * 256,x
    sta CONTENT_TOP + COLS + (COLOR - SCREEN) + (2 - P) * 256,x
    txa
    bne :-
    .endrepeat
    rts
.assert SCROLL_BYTES > 768 && SCROLL_BYTES <= 1024, error, "scroll_text_*: sized for a 23-row move"

; ============================================================================
; scroll_rows_down — content rows X..22 move down one row, to X+1..23
; scroll_rows_up   — content rows X+1..23 move up one row, to X..22
; X = 0..23; with 23 nothing moves. Screen and color RAM both. The row left
; stale (row X going down, row 23 going up) is the caller's to draw.
; A RETURN or a DEL that joins two lines costs this copy, about 1.2K cycles
; for each row that moves, and two rows drawn.
; Clobbers A, X, Y, SCREEN_PTR, CLR_PTR, RV_SCR (= TXT_PTR), RV_CLR, RV_ROWS.
; ============================================================================

scroll_rows_down:
    stx RV_ROWS                    ; the topmost row that moves
    ldx #CONTENT_ROWS-2            ; from the lowest one that does, upwards
@row:
    cpx RV_ROWS
    bcc @done
    jsr scroll_row_ptrs
    ldy #COLS-1
:   lda (SCREEN_PTR),y
    sta (RV_SCR),y
    lda (CLR_PTR),y
    sta (RV_CLR),y
    dey
    bpl :-
    dex
    bpl @row
@done:
    rts

scroll_rows_up:
@row:
    cpx #CONTENT_ROWS-1
    bcs @done
    jsr scroll_row_ptrs
    ldy #COLS-1
:   lda (RV_SCR),y
    sta (SCREEN_PTR),y
    lda (RV_CLR),y
    sta (CLR_PTR),y
    dey
    bpl :-
    inx
    bne @row                       ; (always)
@done:
    rts

; scroll_row_ptrs — for content row X (0..22): SCREEN_PTR / CLR_PTR = that
; row in screen and color RAM, RV_SCR / RV_CLR = the row below it.
; Color RAM is $D400 above screen RAM: same low byte. Preserves X.
scroll_row_ptrs:
    lda row40_lo+1,x
    sta SCREEN_PTR
    sta CLR_PTR
    lda row40_hi+1,x
    clc
    adc #>SCREEN
    sta SCREEN_PTR+1
    adc #>(COLOR - SCREEN)         ; (C=0)
    sta CLR_PTR+1
    lda row40_lo+2,x
    sta RV_SCR
    sta RV_CLR
    lda row40_hi+2,x
    clc
    adc #>SCREEN
    sta RV_SCR+1
    adc #>(COLOR - SCREEN)
    sta RV_CLR+1
    rts
.assert <SCREEN = 0 && <COLOR = 0, error, "scroll_row_ptrs: screen and color RAM must be page-aligned"

; ============================================================================
; fetch_line — copy the line at BUF_PTR into LINE_BUF.
;
; In:  BUF_PTR = first byte of a line, already warped past the gap
;      (= work_buf_end when there is no line: the rows below the text).
; Out: LINE_BUF[0..LINE_LEN) = the line without its CR, at most LINE_MAX
;      bytes of it; LINE_BUF[LINE_LEN] = 0 (matches no keyword, so the
;      colorizer's lookahead stops there).
;      BUF_PTR = first byte of the next line, warped, or work_buf_end.
;
; The text is taken a run at a time — up to the gap, then from the gap's
; end to the end of the buffer — so the inner loop is a plain indexed copy
; with no gap or end-of-buffer test per character.
; Clobbers A, X, Y, TMP.
; ============================================================================

FL_N = TMP                         ; bytes to take from the current run

fetch_line:
    ldx #0                         ; X = bytes stored
@run:
    ; Length of the run that starts at BUF_PTR: up to the gap if BUF_PTR
    ; is below it, else up to the end of the buffer.
    sec
    lda GAP_START
    sbc BUF_PTR
    sta FL_N
    lda GAP_START+1
    sbc BUF_PTR+1
    bcc @after_gap                 ; BUF_PTR is above GAP_START
    bne @long_run
    ldy FL_N
    bne @have_n
    ; BUF_PTR = GAP_START: only when the gap is empty (buf_ptr_warp moved
    ; us otherwise), and then the text simply continues.
@after_gap:
    sec
    lda #<work_buf_end
    sbc BUF_PTR
    sta FL_N
    lda #>work_buf_end
    sbc BUF_PTR+1
    bne @long_run
    ldy FL_N
    bne @have_n
    beq @done                      ; (always) nothing left: end of text
@long_run:
    ldy #255                       ; 256 or more: take 255, come round again
    sty FL_N
@have_n:
    cpx #LINE_MAX
    beq @skip_run                  ; line buffer full: just look for the CR
    ; Never store past LINE_MAX: take at most the room that is left.
    txa
    eor #$FF                       ; 255 - X = LINE_MAX - X
    cmp FL_N
    bcs :+
    sta FL_N
:   ldy #0
@copy:
    lda (BUF_PTR),y
    cmp #PET_CR
    beq @cr
    sta LINE_BUF,x
    inx
    iny
    cpy FL_N
    bne @copy
    beq @advance                   ; (always) run used up, no CR yet

@skip_run:
    ldy #0
@skip:
    lda (BUF_PTR),y
    cmp #PET_CR
    beq @cr
    iny
    cpy FL_N
    bne @skip

@advance:
    clc                            ; BUF_PTR += Y
    jsr @add_y
    jmp @run
@cr:
    sec                            ; BUF_PTR += Y + 1: past the CR
    jsr @add_y
@done:
    stx LINE_LEN
    lda #0
    sta LINE_BUF,x
    rts

@add_y:
    tya
    adc BUF_PTR
    sta BUF_PTR
    bcc :+
    inc BUF_PTR+1
:   ; fall through: a run that ends at the gap continues beyond it

buf_ptr_warp:
    lda BUF_PTR
    cmp GAP_START
    bne @done
    lda BUF_PTR+1
    cmp GAP_START+1
    bne @done
    lda GAP_END
    sta BUF_PTR
    lda GAP_END+1
    sta BUF_PTR+1
@done:
    rts

; ============================================================================
; lookup_screen — A = PETSCII -> A = screen code. Preserves X, Y.
; ============================================================================

lookup_screen:
    stx SAVED_X
    tax
    lda screen_lookup,x
    ldx SAVED_X
    rts

; ============================================================================
; build_screen_lookup — fill the 256-byte conversion table at boot
; ============================================================================

build_screen_lookup:
    ldx #0
@loop:
    txa
    jsr convert_petscii
    sta screen_lookup,x
    inx
    bne @loop
    rts

convert_petscii:
    cmp #$20
    bcc @nondisp
    cmp #$40
    bcc @done
    cmp #$60
    bcc @sub40
    cmp #$80
    bcc @sub20
    cmp #$a0
    bcc @nondisp
    cmp #$c0
    bcc @sub40
    cmp #$ff
    bcc @sub80
    lda #$5e                       ; $FF -> pi
@done:
    rts
@nondisp:
    lda #SCR_SPACE
    rts
@sub40:
    sec
    sbc #$40
    rts
@sub20:
    sec
    sbc #$20
    rts
@sub80:
    sec
    sbc #$80
    rts

; ============================================================================
; cursor_right — move cursor one position right (gap slides right).
; ============================================================================
cursor_right:
    lda GAP_END                    ; at end of document?
    cmp #<work_buf_end
    bne @not_eod
    lda GAP_END+1
    cmp #>work_buf_end
    beq @done
@not_eod:
    ldy #0                         ; slide char from post-gap to pre-gap
    lda (GAP_END),y
    sta (GAP_START),y
    inc GAP_START                  ; advance both pointers
    bne :+
    inc GAP_START+1
:   inc GAP_END
    bne @done
    inc GAP_END+1
@done:
    rts

; ============================================================================
; cursor_left — move cursor one position left (gap slides left).
; ============================================================================
cursor_left:
    lda GAP_START                  ; at beginning of buffer?
    cmp #<work_buf
    bne @not_bof
    lda GAP_START+1
    cmp #>work_buf
    beq @done
@not_bof:
    lda GAP_START                  ; decrement both pointers
    bne :+
    dec GAP_START+1
:   dec GAP_START
    lda GAP_END
    bne :+
    dec GAP_END+1
:   dec GAP_END
    ldy #0                         ; slide char from pre-gap to post-gap
    lda (GAP_START),y
    sta (GAP_END),y
@done:
    rts

; ============================================================================
; get_col — return current column (0-based) in A.
; Walks backward from GAP_START through pre-gap text to nearest CR or BOF.
; Trashes TXT_PTR, TMP. Preserves X, Y.
; ============================================================================
get_col:
    lda GAP_START
    sta TXT_PTR
    lda GAP_START+1
    sta TXT_PTR+1
    lda #0
    sta TMP                        ; column counter
@loop:
    lda TXT_PTR                   ; at BOF?
    cmp #<work_buf
    bne @dec
    lda TXT_PTR+1
    cmp #>work_buf
    beq @done
@dec:
    lda TXT_PTR                   ; TXT_PTR--
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR
    ldy #0
    lda (TXT_PTR),y
    cmp #PET_CR
    beq @done                      ; found CR: column = TMP
    inc TMP
    jmp @loop
@done:
    lda TMP
    rts

; ============================================================================
; line_start_of_cursor — TXT_PTR = address of the first byte of the line the
; cursor (GAP_START) is on; i.e. one past the preceding CR, or work_buf at BOF.
; Bounded by the current line's length. Trashes A; preserves X, Y.
; ============================================================================
line_start_of_cursor:
    lda GAP_START
    sta TXT_PTR
    lda GAP_START+1
    sta TXT_PTR+1
; line_start_back — the same walk from TXT_PTR, anywhere in the text before
; the gap: back to just after the nearest CR at a lower address, or to the
; start of the text. From a line's own CR that is the start of that line.
line_start_back:
@back:
    lda TXT_PTR                   ; at BOF? -> line starts at work_buf
    cmp #<work_buf
    bne @dec
    lda TXT_PTR+1
    cmp #>work_buf
    beq @done
@dec:
    lda TXT_PTR                   ; TXT_PTR--
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR
    ldy #0
    lda (TXT_PTR),y
    cmp #PET_CR
    bne @back                      ; not a CR: keep walking back
    inc TXT_PTR                   ; step past the CR onto the line start
    bne @done
    inc TXT_PTR+1
@done:
    rts

; ============================================================================
; goal_col — COL_SAVE = the column a move up or down aims for: the column
; the cursor was in when the run of such moves began, so that passing
; through a shorter line does not pull the cursor to the left for good.
; main_loop ends the run (GOAL_SET = 0) on any other key.
; Trashes A, TXT_PTR, TMP. Preserves X, Y.
; ============================================================================
goal_col:
    bit GOAL_SET
    bmi :+
    jsr get_col
    sta GOAL_COL
    lda #$FF
    sta GOAL_SET
:   lda GOAL_COL
    sta COL_SAVE
    rts

; ============================================================================
; cursor_down — move cursor to the goal column (goal_col) on the next line.
; ============================================================================
cursor_down:
    ldx #0                         ; X = 1 once the cursor is on the next line
    jsr goal_col
@skip_rest:                        ; walk forward to CR or EOD
    lda GAP_END
    cmp #<work_buf_end
    bne :+
    lda GAP_END+1
    cmp #>work_buf_end
    beq @done                      ; at EOD, nowhere to go
:   ldy #0
    lda (GAP_END),y
    cmp #PET_CR
    beq @found_cr
    jsr cursor_right
    jmp @skip_rest
@found_cr:
    jsr cursor_right               ; step past the CR onto next line
    inx
    lda COL_SAVE
    beq @done
@advance:                          ; move right COL_SAVE chars on new line
    lda GAP_END
    cmp #<work_buf_end
    bne :+
    lda GAP_END+1
    cmp #>work_buf_end
    beq @done
:   ldy #0
    lda (GAP_END),y
    cmp #PET_CR
    beq @done
    jsr cursor_right
    dec COL_SAVE
    bne @advance
@done:
    cpx #1                         ; C=1: moved to the next line
    rts

; ============================================================================
; cursor_up — move cursor to the goal column (goal_col) on the previous line.
; C=1 if it is now on that line; C=0 if there was none (the cursor went to
; the start of the first line instead).
; ============================================================================
cursor_up:
    ldx #0                         ; X = 1 once the cursor is on the previous line
    jsr goal_col
@find_cur_start:                   ; walk left to start of current line
    lda GAP_START                  ; at BOF? cursor is on line 0, can't go up
    cmp #<work_buf
    bne :+
    lda GAP_START+1
    cmp #>work_buf
    beq @done
:   lda GAP_START                  ; peek at char just before cursor
    sta TXT_PTR
    lda GAP_START+1
    sta TXT_PTR+1
    lda TXT_PTR
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR
    ldy #0
    lda (TXT_PTR),y
    cmp #PET_CR
    beq @at_cur_start              ; CR before cursor = we're at line start
    jsr cursor_left
    jmp @find_cur_start
@at_cur_start:
    jsr cursor_left                ; cross the CR into the previous line
    inx
@find_prev_start:                  ; walk left to start of previous line
    lda GAP_START
    cmp #<work_buf
    bne :+
    lda GAP_START+1
    cmp #>work_buf
    beq @at_prev_start             ; BOF = start of prev line
:   lda GAP_START
    sta TXT_PTR
    lda GAP_START+1
    sta TXT_PTR+1
    lda TXT_PTR
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR
    ldy #0
    lda (TXT_PTR),y
    cmp #PET_CR
    beq @at_prev_start             ; CR before cursor = start of prev line
    jsr cursor_left
    jmp @find_prev_start
@at_prev_start:
    lda COL_SAVE
    beq @done
@advance_prev:                     ; move right COL_SAVE chars on prev line
    lda GAP_END
    cmp #<work_buf_end
    bne :+
    lda GAP_END+1
    cmp #>work_buf_end
    beq @done
:   ldy #0
    lda (GAP_END),y
    cmp #PET_CR
    beq @done
    jsr cursor_right
    dec COL_SAVE
    bne @advance_prev
@done:
    cpx #1                         ; C=1: moved to the previous line
    rts

; ============================================================================
; page_down — move the cursor CONTENT_ROWS lines forward, to the goal
; column (goal_col) of that line; to the end of the text if there are
; fewer lines than that below it. RV_ROWS = the lines it moved.
; page_up   — CONTENT_ROWS lines backward; to the start of the text if
; there are fewer above.
;
; Each finds where the cursor is going and then moves the gap there in one
; block (gap_right_to_buf / gap_left_to_txt). They used to be 24 calls of
; cursor_down / cursor_up, which carry the gap along a character at a
; time: about 70K cycles down and 240K up for a screenful of BASIC.
; ============================================================================
page_down:
    jsr goal_col                   ; COL_SAVE = the column to aim for
    lda GAP_END
    sta BUF_PTR
    lda GAP_END+1
    sta BUF_PTR+1
    ldx #CONTENT_ROWS
    jsr skip_lines_fwd             ; BUF_PTR = that line's start
    php
    stx RV_ROWS                    ; RV_ROWS = lines moved: CONTENT_ROWS less
    lda #CONTENT_ROWS              ; the ones that were not there
    sec
    sbc RV_ROWS
    sta RV_ROWS
    plp
    bcs @move                      ; the text ended first: go to its end
    ; Along the line to the goal column, or to its end: a CR, or the stop
    ; byte skip_lines_fwd left at work_buf_end.
    ldy #0
:   cpy COL_SAVE
    beq :+
    lda (BUF_PTR),y
    cmp #PET_CR
    beq :+
    iny
    bne :-
:   tya
    clc
    adc BUF_PTR
    sta BUF_PTR
    bcc @move
    inc BUF_PTR+1
@move:
    jmp gap_right_to_buf

page_up:
    jsr goal_col
    lda GAP_START
    sta TXT_PTR
    lda GAP_START+1
    sta TXT_PTR+1
    ; Back over CONTENT_ROWS + 1 CRs: the first one ends the line above the
    ; cursor's, the last one the line above the line wanted.
    ldx #CONTENT_ROWS + 1
@back:
    lda TXT_PTR
    cmp #<work_buf
    bne :+
    lda TXT_PTR+1
    cmp #>work_buf
    beq @bof
:   lda TXT_PTR                    ; TXT_PTR--
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR
    ldy #0
    lda (TXT_PTR),y
    cmp #PET_CR
    bne @back
    dex
    bne @back
    inc TXT_PTR                    ; past that CR: the start of the line
    bne @col
    inc TXT_PTR+1
    bne @col                       ; (always)
@bof:
    ; The start of the text came first. With one CR still to find, the
    ; first line is exactly CONTENT_ROWS lines up: go to its goal column.
    ; With more, there are fewer lines than that: go to the very start.
    cpx #1
    bne @move
@col:
    ; Along the line to the goal column or its CR. (The line is above the
    ; cursor's, so it has one.)
    ldy #0
:   cpy COL_SAVE
    beq :+
    lda (TXT_PTR),y
    cmp #PET_CR
    beq :+
    iny
    bne :-
:   tya
    clc
    adc TXT_PTR
    sta TXT_PTR
    bcc @move
    inc TXT_PTR+1
@move:
    jmp gap_left_to_txt

; ============================================================================
; gap_right_to_buf — move the cursor forward to BUF_PTR, an address in the
; text after the gap (GAP_END..work_buf_end): the bytes between go to the
; front of the gap, and GAP_END = BUF_PTR.
; gap_left_to_txt  — move the cursor back to TXT_PTR, an address in the
; text before the gap (work_buf..GAP_START): the bytes between go to the
; back of the gap, and GAP_START = TXT_PTR.
;
; The bytes are copied a page at a time through GAP_START and GAP_END
; themselves, 16 cycles each. The copy runs toward the gap's far side, so
; it is safe when the stretch moved is longer than the gap is wide.
; Clobbers A, X, Y, TMP.
; ============================================================================
gap_right_to_buf:
    sec                            ; TMP / X = bytes to move: lo / pages
    lda BUF_PTR
    sbc GAP_END
    sta TMP
    lda BUF_PTR+1
    sbc GAP_END+1
    tax
    ldy #0
    cpx #0
    beq @rest
@page:                             ; whole pages, upwards
    lda (GAP_END),y
    sta (GAP_START),y
    iny
    bne @page
    inc GAP_END+1
    inc GAP_START+1
    dex
    bne @page
@rest:
    cpy TMP
    beq @done
    lda (GAP_END),y
    sta (GAP_START),y
    iny
    bne @rest                      ; (always: TMP is under 256)
@done:
    tya                            ; both pointers on by the last part
    clc
    adc GAP_START
    sta GAP_START
    bcc :+
    inc GAP_START+1
:   lda BUF_PTR
    sta GAP_END
    lda BUF_PTR+1
    sta GAP_END+1
    rts

gap_left_to_txt:
    sec                            ; TMP / X = bytes to move: lo / pages
    lda GAP_START
    sbc TXT_PTR
    sta TMP
    lda GAP_START+1
    sbc TXT_PTR+1
    tax
    sec                            ; GAP_END -= that; GAP_START = TXT_PTR.
    lda GAP_END                    ; The stretch to move is now at GAP_START
    sbc TMP                        ; and goes to GAP_END.
    sta GAP_END
    txa
    eor #$FF
    adc GAP_END+1                  ; (GAP_END+1 - X - borrow)
    sta GAP_END+1
    lda TXT_PTR
    sta GAP_START
    lda TXT_PTR+1
    sta GAP_START+1
    ; Copy from the top down: step both pointers up X pages, take the
    ; part page first, then each whole page under it.
    txa
    clc
    adc GAP_START+1
    sta GAP_START+1
    txa
    clc
    adc GAP_END+1
    sta GAP_END+1
    ldy TMP
    beq @pages
@rest:
    dey
    lda (GAP_START),y
    sta (GAP_END),y
    cpy #0
    bne @rest
@pages:
    cpx #0
    beq @done
    dec GAP_START+1
    dec GAP_END+1
@page:                             ; Y = 0 here: 255 down to 0
    dey
    lda (GAP_START),y
    sta (GAP_END),y
    cpy #0
    bne @page
    dex
    bne @pages
@done:
    rts

; ============================================================================
; ensure_cursor_visible — adjust TOP_LINE/LEFT_COL so cursor is on-screen.
; Computes CURSOR_ROW (0..23) and CURSOR_COL (visual, 0..39).
; ============================================================================
; -----------------------------------------------------------------------------
; PERFORMANCE NOTE (cursor positioning):
;
; The original implementation walked forward from TOP_LINE to GAP_START one
; byte at a time on every call, counting rows and columns. That made the cost
; proportional to the amount of text ABOVE the cursor in the viewport, so each
; keystroke got slower the further down the screen the cursor sat — and typing
; a single line was quadratic in its length (every character re-walked all the
; preceding text). On a 1MHz 6510 this was visible as letters crawling onto the
; bottom rows.
;
; This version never walks the whole pre-cursor span. It does two bounded
; things instead:
;   1. CURSOR_COL comes from get_col, which walks back only to the nearest CR
;      (bounded by line length, ~0..line-length).
;   2. The row is found by walking BACKWARD from the cursor's line start,
;      counting line starts, stopping the instant we reach TOP_LINE (row = the
;      count) or exceed the viewport (re-anchor down). Worst case is one
;      screen-height of content, never the full document or the cursor's depth.
; The gap buffer (GAP_START/GAP_END) remains the single source of truth for the
; cursor; nothing here caches a parallel position that could desync.
; -----------------------------------------------------------------------------
ensure_cursor_visible:
    ; ---- Is cursor above TOP_LINE? (GAP_START < TOP_LINE, 16-bit) ----
    lda GAP_START+1
    cmp TOP_LINE+1
    bcc @cursor_above
    bne @find_row
    lda GAP_START
    cmp TOP_LINE
    bcc @cursor_above

@find_row:
    ; TXT_PTR = start of the cursor's current line (walk back to CR/BOF).
    ; This is bounded by the current line's length.
    jsr line_start_of_cursor       ; -> TXT_PTR = cursor line start
    ; If that line start is already <= TOP_LINE, the cursor line IS at/above
    ; the top; row 0 (the == case) is the normal "typing on the top line".
    lda TXT_PTR+1
    cmp TOP_LINE+1
    bcc @cursor_above              ; line start strictly above TOP_LINE
    bne @count_rows
    lda TXT_PTR
    cmp TOP_LINE
    bcc @cursor_above
    ; line start >= TOP_LINE: count line starts from TOP_LINE up to here.
@count_rows:
    lda #0
    sta CURSOR_ROW
    ; Walk TXT_PTR backward, counting CRs crossed, until it reaches TOP_LINE.
    ; Bounded by viewport height: if the count reaches CONTENT_ROWS the cursor
    ; is below the visible region and we re-anchor.
@cr_back:
    lda TXT_PTR                   ; at TOP_LINE? (done)
    cmp TOP_LINE
    bne @cr_step
    lda TXT_PTR+1
    cmp TOP_LINE+1
    beq @row_done
@cr_step:
    ; TXT_PTR-- ; if the byte we step onto is a CR, we've crossed a line.
    lda TXT_PTR
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR
    ldy #0
    lda (TXT_PTR),y
    cmp #PET_CR
    bne @cr_back
    inc CURSOR_ROW
    lda CURSOR_ROW
    cmp #CONTENT_ROWS
    bcs @cursor_below              ; past last visible row — re-anchor down
    jmp @cr_back
@row_done:
    jmp ensure_cursor_col          ; tail call: column and sideways scroll

@cursor_above:
    ; Re-anchor TOP_LINE to start of cursor's line, then redo.
    jsr line_start_of_cursor
    lda TXT_PTR
    sta TOP_LINE
    lda TXT_PTR+1
    sta TOP_LINE+1
    jmp ensure_cursor_visible

@cursor_below:
    lda #CONTENT_ROWS-1     ; scroll just far enough: cursor on the last row
    jmp anchor_cursor_row

; ============================================================================
; ensure_cursor_col — the column half of ensure_cursor_visible: CURSOR_COL
; from the gap, and LEFT_COL moved if the cursor is outside the window.
;
; On its own this is enough after anything that keeps the cursor on its
; line and adds or removes no CR — a printable insert, a DEL inside a line,
; cursor left/right within a line: CURSOR_ROW and TOP_LINE cannot have
; changed. The caller compares LEFT_COL with its old value to see whether
; the window scrolled.
;
; The window scrolls sideways HSCROLL_STEP columns at a time, not one: every
; change of LEFT_COL repaints the whole screen, so stepping by one made
; each key typed past the right edge cost a full redraw.
; Clobbers A, Y, TXT_PTR, TMP.
; ============================================================================
HSCROLL_STEP = 8

ensure_cursor_col:
    jsr get_col                    ; bounded: walks back to nearest CR only
    sta CURSOR_COL
    cmp LEFT_COL
    bcs @check_right
    ; Left of the window. Show the line from its start if the cursor is
    ; then on screen; otherwise put the cursor HSCROLL_STEP-1 columns in
    ; from the left edge.
    cmp #COLS
    bcc @from_start
    sbc #(HSCROLL_STEP - 1)        ; C=1; no borrow, A >= COLS
    bcs @set_left                  ; (always)
@from_start:
    lda #0
@set_left:
    sta LEFT_COL
    jmp @to_visual
@check_right:
    lda LEFT_COL
    clc
    adc #(COLS - 1)
    bcs @to_visual                 ; window reaches past column 255
    cmp CURSOR_COL
    bcs @to_visual
    ; Right of the window: put the cursor HSCROLL_STEP-1 columns in from
    ; the right edge.
    lda CURSOR_COL
    sec
    sbc #(COLS - HSCROLL_STEP)
    sta LEFT_COL
@to_visual:
    lda CURSOR_COL
    sec
    sbc LEFT_COL
    sta CURSOR_COL
    rts

; ============================================================================
; at_line_start — C=1 if the cursor is at the start of its line: at the
;                 start of the document, or just after a CR.
; at_line_end   — C=1 if the cursor is at the end of its line: on a CR, or
;                 at the end of the document.
; So C=0 means a DEL / cursor-left (at_line_start) or a cursor-right
; (at_line_end) stays inside the line. Clobbers A, Y, TXT_PTR.
; ============================================================================
at_line_start:
    lda GAP_START
    cmp #<work_buf
    bne :+
    lda GAP_START+1
    cmp #>work_buf
    beq @yes                       ; (C=1 from the equal compare)
:   lda GAP_START
    sec
    sbc #1
    sta TXT_PTR
    lda GAP_START+1
    sbc #0
    sta TXT_PTR+1
    ldy #0
    lda (TXT_PTR),y
    cmp #PET_CR
    beq @yes
    clc
@yes:
    rts

at_line_end:
    lda GAP_END
    cmp #<work_buf_end
    bne :+
    lda GAP_END+1
    cmp #>work_buf_end
    beq @yes
:   ldy #0
    lda (GAP_END),y
    cmp #PET_CR
    beq @yes
    clc
@yes:
    rts

; ============================================================================
; anchor_cursor_row — scroll so the cursor's line is on content row A
; (0..CONTENT_ROWS-1), or as near it as the start of the document allows,
; then ensure_cursor_visible.  Used when the cursor drops below the window
; (row CONTENT_ROWS-1).
; ============================================================================
anchor_cursor_row:
    ; Walk backward from cursor (GAP_START) through pre-gap content to find
    ; the line that belongs at the top of the viewport. Bounded by A+1
    ; lines of backward scanning.
    ; Count row+1 CRs back (not row): after the k-th CR, one-past-it is the
    ; start of line L-k+1, so a counter of ROWS-1 put the cursor on row
    ; ROWS-2 and crossing the bottom edge visibly jumped the viewport two
    ; lines instead of scrolling one.
    clc
    adc #1
    sta TMP+1               ; TMP+1: line counter (get_col uses TMP lo only)
    lda GAP_START
    sta TXT_PTR
    lda GAP_START+1
    sta TXT_PTR+1
@cb_back:
    lda TXT_PTR            ; at BOF?
    cmp #<work_buf
    bne @cb_dec
    lda TXT_PTR+1
    cmp #>work_buf
    beq @cb_set_top         ; BOF = start of first line
@cb_dec:
    lda TXT_PTR            ; TXT_PTR--
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR
    ldy #0
    lda (TXT_PTR),y
    cmp #PET_CR
    bne @cb_back
    dec TMP+1
    bne @cb_back            ; need more lines
    ; Found the CR that precedes the target top line — step past it
    inc TXT_PTR
    bne @cb_set_top
    inc TXT_PTR+1
@cb_set_top:
    lda TXT_PTR
    sta TOP_LINE
    lda TXT_PTR+1
    sta TOP_LINE+1
    jmp ensure_cursor_visible

; ============================================================================
; compute_cursor_addr — TXT_PTR = screen RAM address of cursor cell.
; ============================================================================
compute_cursor_addr:
    ; TXT_PTR = CONTENT_TOP + CURSOR_ROW*COLS + CURSOR_COL, via the
    ; row-offset table.  This runs on every idle poll (cursor blink), so
    ; the old repeated-addition multiply burned up to ~370 cycles
    ; thousands of times per second.  CONTENT_TOP is SCREEN + one row,
    ; so content row N uses table entry N+1.
    ldx CURSOR_ROW
    inx
    lda row40_lo,x
    clc
    adc CURSOR_COL
    sta TXT_PTR
    lda row40_hi,x
    adc #0
    sta TXT_PTR+1
    lda TXT_PTR
    clc
    adc #<SCREEN
    sta TXT_PTR
    lda TXT_PTR+1
    adc #>SCREEN
    sta TXT_PTR+1
    rts

; Row-offset table: row40[n] = n * COLS for screen rows 0-24.
; Shared by compute_cursor_addr, pop_row_ptr, pop_color_ptr, and
; render_cursor_row — replaces four multiply-by-repeated-addition loops.
row40_lo:
.repeat 25, I
    .byte <(I*COLS)
.endrepeat
row40_hi:
.repeat 25, I
    .byte >(I*COLS)
.endrepeat

; ============================================================================
; draw_cursor — invert cursor cell (set bit 7 = reverse-video glyph).
; ============================================================================
draw_cursor:
    jsr compute_cursor_addr
    ldy #0
    lda (TXT_PTR),y
    ora #$80
    sta (TXT_PTR),y
    rts

; ============================================================================
; erase_cursor — restore cursor cell (clear bit 7).
; ============================================================================
erase_cursor:
    jsr compute_cursor_addr
    ldy #0
    lda (TXT_PTR),y
    and #$7F
    sta (TXT_PTR),y
    rts

; ============================================================================
; do_insert — insert character in A at the cursor. Silently drops if gap full.
; ============================================================================
do_insert:
    pha                            ; save char across gap check
    lda GAP_START
    cmp GAP_END
    bne @has_room
    lda GAP_START+1
    cmp GAP_END+1
    beq @full
@has_room:
    pla
    ldy #0
    sta (GAP_START),y              ; write char into gap
    inc GAP_START
    bne @done
    inc GAP_START+1
@done:
    rts
@full:
    lda #$FF
    sta BUF_FULL                   ; main_loop reports it
    pla
    rts

; ============================================================================
; show_buf_full — "BUFFER FULL" on the status row for 1.5 s. Keys typed
; meanwhile are dropped: with a key held down they would each be refused
; and reported in turn.
; ============================================================================
show_buf_full:
    lda #0
    sta BUF_FULL
    ldx #buf_full_text - status_msgs
    jsr show_msg_x
:   jsr GETIN
    bne :-
    jmp render_status

; ============================================================================
; insert_return — insert a CR at the cursor, with BASIC auto-line-numbering.
;
; The buffer is kept in plain PETSCII text throughout (keywords are matched by
; the colorizer, and tokenized by MODTOK only on their way to disk), so we
; do NOT tokenize the line here.
;
; Auto-numbering fires only when ALL of these hold:
;   - IS_BASIC is set (assembly source is never auto-numbered)
;   - the cursor is at end-of-line (char to the right is CR or EOF) — pressing
;     RETURN mid-line to split it must NOT inject a number
;   - the current line begins with a decimal line number N
; When it fires we compute the next number from N and the following line's
; number M (if any):
;   - no next line            -> N + 10
;   - gap (M-N) > 10          -> N + 10   (plenty of room, incl. huge gaps)
;   - gap <= 1                -> no room: plain CR, user must renumber
;   - otherwise               -> N + gap/2   (insert halfway)
; The number is inserted as PETSCII digits followed by a space, all via
; do_insert, so it is ordinary editable text (backspace removes it normally).
;
; ZP scratch used: AN_CUR (N), AN_NEXT (M / next), AN_TMP. These are BSS-backed
; 16-bit cells (see declarations near the editor's other scratch).
; ============================================================================
insert_return:
    ; Always insert the CR first; the cursor (GAP_START) advances past it.
    lda #PET_CR
    jsr do_insert

    ; Only auto-number BASIC programs.
    lda IS_BASIC
    beq @plain                      ; $00 = plain text → done

    ; End-of-line check: the char to the RIGHT of the cursor is at GAP_END
    ; (post-gap). If that's the buffer end, or a CR, we were at end-of-line.
    ; (After inserting the CR above, GAP_END is unchanged — it still points at
    ; the first post-gap byte, i.e. the original char to the right of cursor.)
    lda GAP_END
    cmp #<work_buf_end
    bne @check_right_char
    lda GAP_END+1
    cmp #>work_buf_end
    beq @at_eol                     ; cursor was at very end of buffer
@check_right_char:
    ldy #0
    lda (GAP_END),y
    cmp #PET_CR
    bne @plain                      ; mid-line split → no auto-number
@at_eol:
    ; Find the number N of the line we just finished. That line's text is the
    ; pre-gap run ending just before the CR we inserted. Walk TXT_PTR back from
    ; (GAP_START - 1) [the inserted CR] over the line body to its start (BOF or
    ; a preceding CR), then parse the leading digits.
    jsr an_find_cur_line_start      ; TXT_PTR = first byte of current line (pre-gap)
    jsr an_parse_number             ; C=0 and AN_CUR=N if a number was found
    bcs @plain                      ; no leading number → plain CR

    ; Find the next line's number M by scanning the post-gap text from GAP_END
    ; to the next CR, then parsing digits after it. C=1 → no next line.
    jsr an_find_next_number         ; C=0 and AN_NEXT=M, or C=1 (none)
    bcs @use_plus10                 ; last line → N + 10

    ; gap = M - N  (AN_NEXT - AN_CUR), 16-bit
    sec
    lda AN_NEXT
    sbc AN_CUR
    sta AN_TMP
    lda AN_NEXT+1
    sbc AN_CUR+1
    sta AN_TMP+1                     ; AN_TMP = gap

    ; gap <= 1 ? (hi==0 and lo<=1) → no room, plain CR
    lda AN_TMP+1
    bne @gap_big_or_mid             ; hi != 0 → gap >= 256, definitely > 10
    lda AN_TMP
    cmp #2
    bcc @plain                      ; gap 0 or 1 → no room
    ; gap < 256 here. > 10 ?
    cmp #11
    bcs @use_plus10                 ; gap > 10 → N + 10
    ; gap in 2..10 → halfway: N + gap/2
    lsr                              ; A = gap/2 (gap fits in one byte, hi=0)
    clc
    adc AN_CUR
    sta AN_CUR
    lda AN_CUR+1
    adc #0
    sta AN_CUR+1
    jmp @emit

@gap_big_or_mid:
    ; gap >= 256 → always plenty of room → N + 10
@use_plus10:
    clc
    lda AN_CUR
    adc #10
    sta AN_CUR
    lda AN_CUR+1
    adc #0
    sta AN_CUR+1
    ; fall through

@emit:
    ; Range guard: CBM BASIC line numbers max at 63999. If the computed number
    ; reached 64000+ (hi byte >= $FA), there's no valid number to insert — fall
    ; back to a plain CR (same ceiling MODREN uses).
    lda AN_CUR+1
    cmp #$FA
    bcs @plain
    ; Write AN_CUR as PETSCII decimal, then a trailing space, via do_insert.
    jsr an_emit_number
    lda #PET_SPACE
    jsr do_insert
@plain:
    rts

; ----------------------------------------------------------------------------
; an_find_cur_line_start — set TXT_PTR to the first byte of the line that ends
; at the CR just inserted (the byte right before GAP_START). Walks backward
; through pre-gap text to BOF or the CR that precedes this line.
; On return TXT_PTR points at the first character of the current line.
; Note: operates entirely in the pre-gap region, so no gap warp is needed.
; ----------------------------------------------------------------------------
an_find_cur_line_start:
    ; TXT_PTR = GAP_START - 1  (the CR we just inserted)
    lda GAP_START
    sta TXT_PTR
    lda GAP_START+1
    sta TXT_PTR+1
    ; step back over the inserted CR
    lda TXT_PTR
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR
@back:
    ; at BOF? (TXT_PTR == work_buf)
    lda TXT_PTR
    cmp #<work_buf
    bne @dec
    lda TXT_PTR+1
    cmp #>work_buf
    beq @at_start                   ; reached beginning of buffer
@dec:
    ; peek the byte one to the left; if it's a CR, current line starts here
    lda TXT_PTR
    bne :+
    dec TXT_PTR+1
:   dec TXT_PTR
    ldy #0
    lda (TXT_PTR),y
    cmp #PET_CR
    bne @back
    ; TXT_PTR is on the preceding CR — line starts one byte right
    inc TXT_PTR
    bne @at_start
    inc TXT_PTR+1
@at_start:
    rts

; ----------------------------------------------------------------------------
; an_parse_number — parse decimal digits at TXT_PTR (pre-gap) into AN_CUR.
; C=0 if at least one digit was parsed (AN_CUR = value), C=1 if no digit.
; Stops at first non-digit. 16-bit, handles up to 63999.
; ----------------------------------------------------------------------------
an_parse_number:
    lda #0
    sta AN_CUR
    sta AN_CUR+1
    ldy #0
    lda (TXT_PTR),y
    jsr an_is_digit
    bcc @nodigit
@loop:
    ldy #0
    lda (TXT_PTR),y
    jsr an_is_digit
    bcc @done
    ; AN_CUR = AN_CUR*10 + (A-'0')
    sec
    sbc #PET_0
    pha
    jsr an_cur_mul10
    pla
    clc
    adc AN_CUR
    sta AN_CUR
    bcc :+
    inc AN_CUR+1
:   ; advance TXT_PTR (pre-gap, no warp)
    inc TXT_PTR
    bne @loop
    inc TXT_PTR+1
    jmp @loop
@done:
    clc
    rts
@nodigit:
    sec
    rts

; AN_CUR *= 10  (= *8 + *2). Uses AN_TMP. Preserves A? No — caller saves A.
an_cur_mul10:
    lda AN_CUR
    sta AN_TMP
    lda AN_CUR+1
    sta AN_TMP+1
    asl AN_CUR
    rol AN_CUR+1                     ; *2
    asl AN_CUR
    rol AN_CUR+1                     ; *4
    asl AN_CUR
    rol AN_CUR+1                     ; *8
    asl AN_TMP
    rol AN_TMP+1                     ; AN_TMP = orig*2
    lda AN_CUR
    clc
    adc AN_TMP
    sta AN_CUR
    lda AN_CUR+1
    adc AN_TMP+1
    sta AN_CUR+1
    rts

; ----------------------------------------------------------------------------
; an_find_next_number — scan post-gap text from GAP_END to the next CR, then
; parse the digits immediately after it into AN_NEXT.
; C=0 and AN_NEXT = M if a following numbered line exists; C=1 if EOF reached
; first (no next line) or the next line has no leading digit.
; Uses BUF_PTR as a scratch walker (restored by caller's redraw path; the
; editor recomputes BUF_PTR via ensure_cursor_visible after RETURN).
; ----------------------------------------------------------------------------
an_find_next_number:
    lda GAP_END
    sta BUF_PTR
    lda GAP_END+1
    sta BUF_PTR+1
    jmp @scan
@none_tramp:                        ; near trampoline — @none is >127 bytes away
    jmp @none
@scan:
@find_cr:
    ; at EOF? (BUF_PTR == work_buf_end)
    lda BUF_PTR+1
    cmp #>work_buf_end
    bne @rd
    lda BUF_PTR
    cmp #<work_buf_end
    beq @none_tramp
@rd:
    ldy #0
    lda (BUF_PTR),y
    cmp #PET_CR
    beq @after_cr
    ; advance (post-gap only; no gap to cross going forward from GAP_END)
    inc BUF_PTR
    bne @find_cr
    inc BUF_PTR+1
    jmp @find_cr
@after_cr:
    ; step past the CR to the first char of the next line
    inc BUF_PTR
    bne :+
    inc BUF_PTR+1
:   ; at EOF right after CR? then no next line content
    lda BUF_PTR+1
    cmp #>work_buf_end
    bne @parse
    lda BUF_PTR
    cmp #<work_buf_end
    beq @none_tramp
@parse:
    ; parse digits at BUF_PTR into AN_NEXT
    lda #0
    sta AN_NEXT
    sta AN_NEXT+1
    ldy #0
    lda (BUF_PTR),y
    jsr an_is_digit
    bcc @none                       ; next line has no number
@nloop:
    ldy #0
    lda (BUF_PTR),y
    jsr an_is_digit
    bcc @ok
    sec
    sbc #PET_0
    pha
    ; AN_NEXT *= 10 via AN_TMP
    lda AN_NEXT
    sta AN_TMP
    lda AN_NEXT+1
    sta AN_TMP+1
    asl AN_NEXT
    rol AN_NEXT+1
    asl AN_NEXT
    rol AN_NEXT+1
    asl AN_NEXT
    rol AN_NEXT+1
    asl AN_TMP
    rol AN_TMP+1
    lda AN_NEXT
    clc
    adc AN_TMP
    sta AN_NEXT
    lda AN_NEXT+1
    adc AN_TMP+1
    sta AN_NEXT+1
    pla
    clc
    adc AN_NEXT
    sta AN_NEXT
    bcc :+
    inc AN_NEXT+1
:   inc BUF_PTR
    bne @nloop
    inc BUF_PTR+1
    jmp @nloop
@ok:
    clc
    rts
@none:
    sec
    rts

; ----------------------------------------------------------------------------
; an_emit_number — write AN_CUR as PETSCII decimal (no leading zeros) via
; do_insert. Destroys AN_CUR.
; ----------------------------------------------------------------------------
an_emit_number:
    jsr num_to_dec
    ldx #0
@out:
    lda DEC_BUF,x
    jsr do_insert                   ; preserves X
    inx
    cpx DEC_LEN
    bne @out
    rts

; ----------------------------------------------------------------------------
; num_to_dec — AN_CUR (0..65535) to decimal digits in DEC_BUF, no leading
; zeros; DEC_LEN = number of digits (1..5). The digits are $30-$39, which is
; both PETSCII and screen code. Destroys AN_CUR; clobbers A, X, Y, AN_TMP.
; Shared by an_emit_number and the assembler's error line (asm_show_err).
; ----------------------------------------------------------------------------
num_to_dec:
    ldy #0                          ; digits stored so far
    ldx #0                          ; divisor index 0..3 (10000,1000,100,10)
@digit:
    lda #PET_0
    sta AN_TMP                      ; this digit, as a character
@sub:
    lda AN_CUR                      ; AN_CUR - divisor, kept only if >= 0
    sec
    sbc an_div_lo,x
    sta AN_TMP+1
    lda AN_CUR+1
    sbc an_div_hi,x
    bcc @digit_done
    sta AN_CUR+1
    lda AN_TMP+1
    sta AN_CUR
    inc AN_TMP
    bne @sub                        ; (always)
@digit_done:
    lda AN_TMP
    cmp #PET_0
    bne @keep
    cpy #0
    beq @next                       ; a leading zero: not stored
@keep:
    sta DEC_BUF,y
    iny
@next:
    inx
    cpx #4
    bne @digit
    lda AN_CUR                      ; the units digit is always stored
    ora #PET_0
    sta DEC_BUF,y
    iny
    sty DEC_LEN
    rts

an_div_lo: .byte <10000, <1000, <100, <10
an_div_hi: .byte >10000, >1000, >100, >10

; ----------------------------------------------------------------------------
; an_is_digit — C=1 if A is PETSCII '0'..'9', else C=0. Preserves A.
; ----------------------------------------------------------------------------
an_is_digit:
    cmp #PET_0
    bcc @no
    cmp #PET_9+1
    bcs @no
    sec
    rts
@no:
    clc
    rts

; ============================================================================
; do_backspace — delete the character to the left of the cursor.
; ============================================================================
do_backspace:
    lda GAP_START                  ; at BOF?
    cmp #<work_buf
    bne @not_bof
    lda GAP_START+1
    cmp #>work_buf
    beq @done
@not_bof:
    lda GAP_START
    bne :+
    dec GAP_START+1
:   dec GAP_START
@done:
    rts

; ============================================================================
; do_tab_complete — CTRL+I keyword completion
;
; Completes the alphabetic word immediately before the cursor to the next
; BASIC keyword whose name starts with that prefix (scanning kw_strtab in
; token order, $80..$D8).  Successive CTRL+I presses cycle through all
; matching keywords, wrapping at the end.  When the scan exhausts all
; matches the previously-completed keyword is silently restored and the
; cycling session ends (COMPL_ACTIVE cleared), so the next CTRL+I starts
; fresh from $80 again.
;
; Only completes when the cursor is immediately AFTER the partial word
; with no alphabetic char immediately to the right (guards against
; completing mid-word).
;
; State (BSS):
;   COMPL_ACTIVE  $FF = cycling; $00 = idle (cleared by main_loop on any
;                 non-CTRL+I key, so cursor moves, edits, etc. end a session)
;   COMPL_PFXLEN  length of the original typed prefix (1..8), preserved
;                 across cycling so the comparison stays anchored
;   COMPL_TOK     token of the last completion ($80..$D8)
;   TC_DELCNT     chars removed from GAP_START; used to restore on no-match
;
; ZP used:  TXT_PTR (backward scan + kw_strtab walk),
;           TMP      (pointer to prefix chars in gap, for comparison),
;           KW_TOKEN (ZP_SCRATCH+0, current token during scan; safe to alias here
;                     because tab completion never overlaps colorization)
; Clobbers: A, X, Y
; ============================================================================

do_tab_complete:
    lda COMPL_ACTIVE
    bne @cycling

; ---- Fresh: count the alphabetic prefix immediately before GAP_START ------
@fresh:
    lda GAP_START
    sta TXT_PTR
    lda GAP_START+1
    sta TXT_PTR+1
    lda #0
    sta COMPL_PFXLEN

@pfx_loop:
    ; Stop at BOF
    lda TXT_PTR
    cmp #<work_buf
    bne @pfx_dec
    lda TXT_PTR+1
    cmp #>work_buf
    beq @pfx_done
@pfx_dec:
    lda TXT_PTR
    bne @pfx_noh
    dec TXT_PTR+1
@pfx_noh:
    dec TXT_PTR
    ldy #0
    lda (TXT_PTR),y
    cmp #$41                    ; < 'A'?
    bcc @pfx_done
    cmp #$5B                    ; > 'Z' (i.e. $5A)?
    bcs @pfx_done
    inc COMPL_PFXLEN
    jmp @pfx_loop

@pfx_done:
    lda COMPL_PFXLEN
    bne @pfx_nonzero
    jmp @tc_rts                 ; nothing to complete
@pfx_nonzero:

    ; Guard: don't complete if cursor is mid-word (alpha char right of cursor)
    lda GAP_END
    cmp #<work_buf_end
    bne @chk_trail
    lda GAP_END+1
    cmp #>work_buf_end
    beq @fresh_go               ; at EOF, no trailing char
@chk_trail:
    ldy #0
    lda (GAP_END),y
    cmp #$41
    bcc @fresh_go
    cmp #$5B
    bcs @fresh_go               ; >= $5B: not a letter, proceed
    jmp @tc_rts                 ; $41..$5A: trailing letter, bail

@fresh_go:
    ; Rewind GAP_START by COMPL_PFXLEN to expose the prefix chars for comparison.
    ; They remain physically in the buffer at [new GAP_START .. GAP_START + PFXLEN - 1].
    lda COMPL_PFXLEN
    sta TC_DELCNT
    jsr tc_rewind_gap
    lda #$80
    sta COMPL_TOK
    jmp @do_scan

; ---- Cycling: undo current completion, step to the next token -------------
@cycling:
    ; Delete count = full length of the currently-displayed keyword.
    lda COMPL_TOK
    sec
    sbc #$80
    tax
    lda kw_len_tab,x
    sta TC_DELCNT
    jsr tc_rewind_gap
    ; Advance COMPL_TOK, wrapping $D8 -> $80.
    inc COMPL_TOK
    lda COMPL_TOK
    cmp #$D9
    bcc @do_scan
    lda #$80
    sta COMPL_TOK
    ; fall through into @do_scan

; ---- Scan kw_strtab from COMPL_TOK onward for a prefix match --------------
@do_scan:
    ; TMP = GAP_START = first byte of the exposed prefix (in the gap hole).
    lda GAP_START
    sta TMP
    lda GAP_START+1
    sta TMP+1

    ; TXT_PTR = kw_strtab base; KW_TOKEN (ZP_SCRATCH+0) walks token bytes $80..$D8.
    lda #<kw_strtab
    sta TXT_PTR
    lda #>kw_strtab
    sta TXT_PTR+1
    lda #$80
    sta KW_TOKEN

    ; Skip entries that precede COMPL_TOK.
@scan_skip:
    lda KW_TOKEN
    cmp COMPL_TOK
    beq @scan_try
    sec
    sbc #$80
    tax
    lda kw_len_tab,x
    clc
    adc TXT_PTR
    sta TXT_PTR
    bcc @scan_skip_noh
    inc TXT_PTR+1
@scan_skip_noh:
    inc KW_TOKEN
    jmp @scan_skip

    ; Try matching KW_TOKEN's keyword against the prefix.
@scan_try:
    lda KW_TOKEN
    cmp #$D9                    ; past last keyword?
    bcc @scan_try_cont
    jmp @no_match
@scan_try_cont:
    sec
    sbc #$80
    tax
    lda kw_len_tab,x            ; keyword length
    cmp COMPL_PFXLEN
    bcs @scan_try_cmp           ; length >= pfxlen, proceed to compare
    jmp @scan_next              ; shorter than prefix — impossible match
@scan_try_cmp:

    ; Compare first COMPL_PFXLEN chars of keyword against prefix in gap.
    ; TXT_PTR -> keyword, TMP -> prefix chars (both uppercase PETSCII).
    ldy #0
@cmp_loop:
    cpy COMPL_PFXLEN
    beq @match                  ; all prefix chars matched
    lda (TXT_PTR),y            ; keyword char
    cmp (TMP),y                 ; prefix char in buffer
    bne @scan_next              ; mismatch
    iny
    jmp @cmp_loop

@scan_next:
    ; Advance TXT_PTR past this keyword's chars; bump token.
    ; X = KW_TOKEN - $80 is still valid from @scan_try_cont on both paths here.
    lda kw_len_tab,x
    clc
    adc TXT_PTR
    sta TXT_PTR
    bcc @scan_nxt_noh
    inc TXT_PTR+1
@scan_nxt_noh:
    inc KW_TOKEN
    jmp @scan_try

; ---- Match: insert the full keyword into the gap --------------------------
; TXT_PTR points to the keyword's start in kw_strtab; KW_TOKEN is the token.
; X = KW_TOKEN - $80 on entry (set by @scan_try_cont, not clobbered by @cmp_loop).
@match:
    lda KW_TOKEN
    sta COMPL_TOK
    lda kw_len_tab,x        ; X still = KW_TOKEN - $80; lda/sta below don't touch X
    sta TC_DELCNT               ; down-counter for insert loop
    lda #$FF
    sta COMPL_ACTIVE
    ; Insert loop: ldy #0 each iteration because do_insert clobbers Y.
@ins_loop:
    lda TC_DELCNT
    beq @ins_done
    ldy #0
    lda (TXT_PTR),y
    jsr do_insert
    inc TXT_PTR
    bne @ins_noh
    inc TXT_PTR+1
@ins_noh:
    dec TC_DELCNT
    jmp @ins_loop

@ins_done:
    lda #$FF
    sta IS_DIRTY
    ; Fast-path render: if LEFT_COL didn't change, repaint only the cursor row.
    lda LEFT_COL
    sta FP_LEFT_SAVE            ; borrow the existing scroll-detect scratch
    jsr ensure_cursor_visible
    lda LEFT_COL
    cmp FP_LEFT_SAVE
    bne @full_render
    jsr render_cursor_row
    jsr draw_cursor
    rts
@full_render:
    jsr render_viewport
    jsr draw_cursor
    rts

; ---- No match: restore GAP_START; reset cycling state ---------------------
@no_match:
    ; The chars are still physically in the buffer.  Re-advancing GAP_START
    ; by TC_DELCNT bytes restores the previous visible state with zero copies.
    lda TC_DELCNT
    clc
    adc GAP_START
    sta GAP_START
    bcc @nm_noh
    inc GAP_START+1
@nm_noh:
    lda #$00
    sta COMPL_ACTIVE
@tc_rts:
    rts

; ============================================================================
; tc_rewind_gap — decrement GAP_START by A bytes.
; Equivalent to A calls to do_backspace, no BOF check needed since
; COMPL_PFXLEN was measured from actual buffer content.
; Clobbers: A, X
; ============================================================================
tc_rewind_gap:
    beq @rw_done        ; A=0: nothing to rewind (guard against 256-decrement wrap)
    tax
@rw_loop:
    lda GAP_START
    bne @rw_noh
    dec GAP_START+1
@rw_noh:
    dec GAP_START
    dex
    bne @rw_loop
@rw_done:
    rts
    
.include "modules.asm"

; ============================================================================
; Hardcoded test buffer (cold-start content — remove once file load works)
; ============================================================================

; ============================================================================
; test_buffer — plain-PETSCII BASIC source used on cold start.
; The buffer is kept in plain text throughout; colorize_row matches keyword
; strings and render_viewport renders bytes literally.
; ============================================================================

test_buffer:
    .byte "10 print ", $22, "hello, petproject!", $22, PET_CR
    .byte "20 for i=1 to 10", PET_CR
    .byte "30   print i, i*i, i*i*i", PET_CR
    .byte "40 next i", PET_CR
    .byte "50 goto 10", PET_CR
    .byte "60 end", PET_CR
    .byte PET_CR
buffer_end:

; ============================================================================
; Uninitialized data (BSS)
; ============================================================================

; ============================================================================
; C128-only code: startup, MMU/keys restore, far-access helpers (at the end
; of the code so the entry-path branches above stay in range).
; ============================================================================
.ifdef TARGET_C128
    ; ------------------------------------------------------------------
    ; c128_init — one-time C128 setup, called from start after the MMU
    ; store. Everything here is undone by the quit path.
    ; ------------------------------------------------------------------
c128_init:
    ; Memory map for the session (layout.inc, "C128"): make the bottom 16 K
    ; common to both banks — that is this whole image plus everything the
    ; KERNAL and the screen use — then map bank 1, where the 32 K buffer
    ; lives. The two preconfiguration registers hold the editor's map
    ; (bank 1) and the modules' map (bank 0); the module call and the
    ; far-access helpers switch between them with one store each. The
    ; originals are saved for the quit path.
    lda C128_MMU_RCR
    sta C128_MMU_SAVE+0
    and #C128_RCR_COMMON_MASK
    ora #C128_RCR_COMMON16K
    sta C128_MMU_RCR
    lda C128_MMU_PCR_A
    sta C128_MMU_SAVE+1
    lda C128_MMU_PCR_B
    sta C128_MMU_SAVE+2
    lda #C128_CFG_EDITOR
    sta C128_MMU_PCR_A
    lda #C128_CFG_SESSION
    sta C128_MMU_PCR_B
    sta C128_MMU_LOAD_A            ; CR := bank-1 map; the buffer is now addressable
    ; KERNAL LOAD/SAVE/OPEN take their data and filename banks from $C6/$C7.
    ; BASIC sets them before each of its own DOS commands; nothing in the
    ; editor session writes them, so pointing both at bank 0 once is enough.
    ; The module loader repeats it before LOAD anyway.
    lda #0
    tax
    jsr C128_SETBNK
    ; This is a 40-column program. If the 80-column screen is active, swap —
    ; the KERNAL keeps both editors' state, so the user's 80-column session
    ; is intact when we swap back.
    bit C128_MODE
    bpl :+
    jsr C128_SWAPPER
:
    ; F1-F8 are programmable keys on the C128: the screen editor expands them
    ; into strings ("GRAPHIC", "DLOAD", ...) before GETIN sees anything, so
    ; the $85-$8C codes the key dispatch expects never arrive. Redefine each
    ; as the single byte the C64 KERNAL delivers, and make SHIFT-RUN and HELP
    ; produce nothing. We overwrite PKYLEN[0..9] and PKYDEF[0..7] — 18
    ; contiguous bytes — and save exactly those so quit can restore them.
    ldx #C128_PKEY_SAVE_LEN-1
:   lda C128_PKYLEN,x
    sta C128_PKEY_SAVE,x
    dex
    bpl :-
    ldx #7
:   lda #1
    sta C128_PKYLEN,x
    lda c128_fkey_codes,x
    sta C128_PKYDEF,x
    dex
    bpl :-
    lda #0
    sta C128_PKYLEN+8              ; SHIFT-RUN/STOP
    sta C128_PKYLEN+9              ; HELP
    rts

c128_fkey_codes:                   ; key 1..8 = F1..F8, as C64 PETSCII
    .byte $85,$89,$86,$8A,$87,$8B,$88,$8C

    ; Undo c128_init's key table change (called from the quit path).
c128_restore_keys:
    ldx #C128_PKEY_SAVE_LEN-1
:   lda C128_PKEY_SAVE,x
    sta C128_PKYLEN,x
    dex
    bpl :-
    rts

    ; 2 MHz with the display blanked, and back. Used by the module call
    ; wrapper in modules.asm for compute-only modules (c128_fast_ok).
c128_fast:
    lda C128_VIC_CTRL1
    and #<~C128_VIC_DEN
    sta C128_VIC_CTRL1
    lda #1
    sta C128_VIC_CLKRATE
    rts
c128_slow:
    lda #0
    sta C128_VIC_CLKRATE
    lda C128_VIC_CTRL1
    ora #C128_VIC_DEN
    sta C128_VIC_CTRL1
    rts

    ; Undo c128_init's MMU changes: back to bank 0 with I/O, then the
    ; original preconfiguration registers and common-RAM size.
c128_restore_mmu:
    sta C128_MMU_LOAD_B            ; CR := bank-0 map (I/O visible for the rest)
    lda C128_MMU_SAVE+1
    sta C128_MMU_PCR_A
    lda C128_MMU_SAVE+2
    sta C128_MMU_PCR_B
    lda C128_MMU_SAVE+0
    sta C128_MMU_RCR
    rts

    ; ------------------------------------------------------------------
    ; Far-access helpers — the targets of the far_api jump table.
    ; Called by modules running in bank 0. Switch to the bank-1 map, do
    ; the one indirect access, switch back. `sta` to the MMU load
    ; registers ignores the value and leaves A and the flags alone, so
    ; the caller sees exactly what `lda (ptr),y` / `sta (ptr),y` would
    ; have given it. This code is in common RAM, so it stays visible
    ; across the switch; the pointers are zero page, also common.
    ; ------------------------------------------------------------------
.macro far_helpers ptr, ldaname, staname
ldaname:
    sta C128_MMU_LOAD_A
    lda (ptr),y
    sta C128_MMU_LOAD_B
    rts
staname:
    sta C128_MMU_LOAD_A
    sta (ptr),y
    sta C128_MMU_LOAD_B
    rts
.endmacro
    far_helpers ZP_PTR0, far_lda_ptr0, far_sta_ptr0
    far_helpers ZP_PTR1, far_lda_ptr1, far_sta_ptr1
    far_helpers ZP_PTR2, far_lda_ptr2, far_sta_ptr2
    far_helpers ZP_PTR3, far_lda_ptr3, far_sta_ptr3
    far_helpers TXT_PTR, far_lda_txtptr, far_sta_txtptr
    far_helpers LPTR,    far_lda_lptr,   far_sta_lptr
    far_helpers ZP_SCRATCH+4, far_lda_scr4, far_sta_scr4
    .assert TXT_PTR = ZP_EDITOR + $11, lderror, "TXT_PTR moved; update buf_lda/buf_sta in layout.inc"
    .assert LPTR = ZP_EDITOR + $13, lderror, "LPTR moved; update buf_lda/buf_sta in layout.inc"
.endif

.segment "BSS"

; Screen code lookup table
screen_lookup:   .res 256

; ---- Settings block ----
; All runtime-mutable settings live here. init_settings writes defaults;
; load_settings will overlay from petproject.cfg once that is implemented.
; The order and offsets of this block are referenced in the save_settings
; implementation notes — keep them stable or update both together.

; The five settings are in SET_ROW_* order, so the popover reads and writes
; the one on row X as SETTING_DRIVE,x (asserted below).
SETTING_DRIVE:  .res 1             ; device number for file I/O (default 8, range 8–11)
SETTING_BORDER: .res 1             ; border color (C64 color index 0–15)
SETTING_BG:     .res 1             ; background color (C64 color index 0–15)
SETTING_FG:     .res 1             ; foreground / text color (C64 color index 0–15)
SETTING_BLINK:  .res 1             ; cursor blink: 0=off, 1=on
.assert SETTING_BORDER = SETTING_DRIVE + SET_ROW_BORDER, error, "settings block out of SET_ROW_* order"
.assert SETTING_BG     = SETTING_DRIVE + SET_ROW_BG,     error, "settings block out of SET_ROW_* order"
.assert SETTING_FG     = SETTING_DRIVE + SET_ROW_FG,     error, "settings block out of SET_ROW_* order"
.assert SETTING_BLINK  = SETTING_DRIVE + SET_ROW_BLINK,  error, "settings block out of SET_ROW_* order"
PROG_DRIVE:     .res 1             ; drive the editor was loaded from; modules load from it

MOD_SEL_ROW:          .res 1   ; currently selected row in picker
MOD_ITEM_TMP:         .res 1
MOD_TMP:              .res 1   ; scratch byte for module popup

; ---- Settings popover scratch ----
SETTINGS_ROW:     .res 1          ; currently highlighted row (0..SET_ROW_MAX)
SETTINGS_ROW_TMP: .res 1          ; loop counter in settings_draw_all
POP_ROW_CTR:      .res 1          ; row counter in settings_draw_box side loop
POP_ROW_TMP:      .res 1          ; screen row number of current settings row being drawn
POP_LBL_IDX:      .res 1          ; byte index into current label string

; ---- File I/O scratch ----
FNAME_BUF:       .res 16            ; filename entered by user (PETSCII, not NUL-term)
FNAME_LEN:       .res 1             ; length of FNAME_BUF content (must follow it)
FNAME_STASH:     .res 17            ; FNAME_BUF+FNAME_LEN saved around a load
DSK_PEND_FNAME:  .res 16            ; MODDSK's chosen file, adopted on load
DSK_PEND_LEN:    .res 1
DSK_PEND_TYPE:   .res 1             ; its CBM type byte ($81 = SEQ)
SAVE_CUR:        .res 2             ; cursor (GAP_START) while a BASIC save has the gap moved
SAVE_LAST:       .res 1             ; last byte a text save wrote
IO_STATUS:       .res 1             ; ST value captured after file operations
PROMPT_IS_SAVE:  .res 1
LOAD_AS_SOURCE:  .res 1             ; F6 load: 1 = force SEQ source (",S,R", no
                                   ; BASIC/ML detection); 0 = normal F3 behavior
IO_END_LO:       .res 1
IO_END_HI:       .res 1
IO_SCRATCH:      .res 1
DRIVE_MSG:       .res COLS + 1      ; the drive's last status line, as screen
                                    ; codes, zero-terminated (drive_error)
STATUS_SAVE:     .res 2 * COLS      ; the status row and its colors, while
                                    ; "LOADING <module>" is on it
BUF_FULL:        .res 1             ; $FF = an insert found the buffer full
GOAL_COL:        .res 1             ; column a run of up/down moves aims for
GOAL_SET:        .res 1             ; $FF = GOAL_COL is valid (see goal_col)
IO_NAME_BUF:     .res 24            ; "@0:"+name(16)+",S,W" worst case = 23
IO_NAME_BUF_LEN: .res 1
IS_BASIC:        .res 1   ; $FF = BASIC program, $00 = plain text
IS_NEW_FILE:     .res 1   ; $FF = new unsaved file
IS_DIRTY:        .res 1   ; $FF = buffer modified since last save/load
FP_TOP_SAVE:     .res 2     ; saved TOP_LINE for fast-path scroll detection
FP_LEFT_SAVE:    .res 1     ; saved LEFT_COL for fast-path scroll detection

; ---- Row rendering (fetch_line / colorize_line / rv_row_loop) ----
LINE_BUF:        .res 256   ; the line being drawn, + a 0 terminator
COLOR_BUF:       .res 256   ; its colors, one per column
LINE_LEN:        .res 1     ; bytes in LINE_BUF (0..LINE_MAX)
RV_ROWS:         .res 1     ; rows left to draw

; ---- Auto-line-numbering scratch (insert_return) ----
AN_CUR:          .res 2     ; current line number N (then computed next number)
AN_NEXT:         .res 2     ; next line number M
AN_TMP:          .res 2     ; 16-bit scratch (gap, mul10 temp, num_to_dec)
DEC_BUF:         .res 5     ; num_to_dec: the digits, most significant first
DEC_LEN:         .res 1     ; num_to_dec: how many

; ---- Tab completion state ----
COMPL_ACTIVE: .res 1    ; $FF = cycling in progress, $00 = idle
COMPL_PFXLEN: .res 1    ; length of the original typed prefix (1..8)
COMPL_TOK:    .res 1    ; BASIC token of the last completion ($80..$D8)
TC_DELCNT:    .res 1    ; chars removed from gap (used to restore on no-match)

; ---- Editor buffer ----
.ifdef TARGET_C128
C128_PKEY_SAVE_LEN = 18            ; PKYLEN[0..9] + PKYDEF[0..7], contiguous
C128_PKEY_SAVE: .res C128_PKEY_SAVE_LEN
C128_MMU_SAVE:  .res 3             ; RCR, PCR A, PCR B as found at startup
C128_ASM_ERR_LEN = 24              ; MODASM's ASM_ERR, line (2), message (21)
C128_ASM_ERR:   .res C128_ASM_ERR_LEN ; copied out of bank 0 after a module call
; The buffer is not part of this image: it is bank 1, $4000-$BFFF
; (layout.inc). Same symbols as the C64 build, so nothing else changes.
work_buf     = EDITOR_BUF_BASE
work_buf_end = EDITOR_BUF_BASE + EDITOR_BUF_SIZE
.else
; The buffer is whatever lies between the end of the editor's variables and
; EDITOR_END, less one byte: nothing is reserved for it, so this must stay
; the last thing in the BSS segment. Every byte the editor's code or
; variables shrink by goes to the buffer, and every byte they grow by comes
; out of it; the link fails if that leaves less than EDITOR_BUF_MIN.
work_buf:
work_buf_end = EDITOR_END - 1      ; the last byte is the spare byte after
                                   ; the buffer: save_basic puts a CR there
                                   ; for MODTOK when the text runs to the
                                   ; end without one
.import __BSS_RUN__: absolute, __BSS_SIZE__: absolute
.assert work_buf = __BSS_RUN__ + __BSS_SIZE__, lderror, "work_buf is not the last thing in BSS: something is declared after it"
.assert work_buf_end - work_buf >= EDITOR_BUF_MIN, lderror, "the editor has grown until the buffer is smaller than EDITOR_BUF_MIN (layout.inc)"
.endif
.segment "CODE"
