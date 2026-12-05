; ============================================================================
; loadsave.asm — File I/O for PETProject
;
; All disk I/O uses the standard Kernal entry points (LOAD, SETNAM, SETLFS,
; OPEN, CHKIN/CHKOUT, CHRIN/CHROUT, CLOSE, CLRCHN).  No fast-loader code or
; resident driver — fastloader cartridges or JiffyDOS installed by the user
; accelerate LOAD transparently.
;
; User file load path: OPEN/CHRIN, NOT Kernal LOAD.  Reason: our save path
;   (below) writes raw bytes via OPEN/CHROUT with no PRG header.  Kernal
;   LOAD always consumes the first 2 bytes of a file as a load-address
;   header, which would corrupt header-less text files.  OPEN/CHRIN reads
;   every byte as data.  Cost: fastloader cartridges only hook LOAD, so
;   user file loads run at standard 1541 speed.  Module loads (which DO
;   have proper PRG headers) use Kernal LOAD in modules.asm and benefit
;   from any installed fastloader.
;
; User file save path: simple synchronous OPEN/CHKOUT/CHROUT with "@0:"
;   overwrite prefix.  BASIC files are tokenized via MODTOK before
;   writing, detokenized via MODDET after, to keep work_buf in plain text
;   throughout.
; ============================================================================

PROMPT_NAME_COL   = 6
PROMPT_MAX_LEN    = 16
PROMPT_BLINK_MASK = $10

IO_LA             = 2         ; logical file number we'll use for I/O

; ============================================================================
; do_load_file — F3 handler. Loads a PRG: BASIC PRGs are detokenized, ML PRGs
; are disassembled, other content shown as text (existing behavior).
; ============================================================================

do_load_file:
    lda #0
    sta LOAD_AS_SOURCE      ; F3 = normal PRG load (with type detection)
    sta PROMPT_IS_SAVE
    jsr prompt_stash_fname  ; keep current filename so cancel can restore it
    lda #0
    sta FNAME_LEN           ; load prompt starts blank

    lda #<prompt_lbl_load
    sta LPTR
    lda #>prompt_lbl_load
    sta LPTR+1
    jsr draw_filename_prompt        ; C=1 → cancelled
    bcc :+
    ; Cancelled: restore the filename the prompt clobbered and repaint the
    ; status row the prompt drew over.  IS_BASIC is untouched here — it is
    ; only cleared in load_body, after the prompt is confirmed, so a
    ; cancelled load can't flip a BASIC document to "plain text" (which
    ; would make the next save write an untokenized, corrupt PRG).
    jsr prompt_restore_fname
    jmp render_status
:
    jmp load_body                   ; into shared load body

; ============================================================================
; do_load_source_file — F6 handler. Loads a raw SEQ text source file (e.g. an
; externally-created assembly source). Opens with ",S,R" so genuine SEQ files
; open, and treats the content as plain text — no BASIC/ML detection. This is
; the counterpart to F3: F3 for programs, F6 for source.
; ============================================================================

do_load_source_file:
    lda #1
    sta LOAD_AS_SOURCE      ; F6 = force SEQ source load, no detection
    lda #0
    sta PROMPT_IS_SAVE
    jsr prompt_stash_fname  ; keep current filename so cancel can restore it
    lda #0
    sta FNAME_LEN           ; load prompt starts blank

    lda #<prompt_lbl_load
    sta LPTR
    lda #>prompt_lbl_load
    sta LPTR+1
    jsr draw_filename_prompt        ; C=1 → cancelled
    bcc :+
    jsr prompt_restore_fname        ; cancelled — undo prompt clobber
    jmp render_status               ; repaint status row over the prompt
:
    jmp load_body                   ; into shared body (keeps LOAD_AS_SOURCE=1)

; ----------------------------------------------------------------------------
; prompt_stash_fname / prompt_restore_fname — save and restore
; FNAME_BUF/FNAME_LEN around a filename prompt, so cancelling the prompt
; doesn't lose the document's remembered filename. The stash also has to
; survive the load itself (a failed load restores it), so it has its own
; buffer: IO_NAME_BUF is rebuilt for the F6 ",S,R" open.
; ----------------------------------------------------------------------------

prompt_stash_fname:
    ldy #16
:   lda FNAME_BUF,y             ; FNAME_LEN follows FNAME_BUF
    sta FNAME_STASH,y
    dey
    bpl :-
    rts

prompt_restore_fname:
    ldy #16
:   lda FNAME_STASH,y
    sta FNAME_BUF,y
    dey
    bpl :-
    rts

; ============================================================================
; do_load_file_from_fname — load body only, no filename prompt.
;
; Called by run_selected_module when MOD_STATUS=$04 (MODDSK has already
; written the chosen filename into FNAME_BUF/FNAME_LEN).
; On entry: FNAME_BUF and FNAME_LEN must already be set by the caller.
; ============================================================================

do_load_file_from_fname:
    lda #0                  ; normal PRG behavior
load_from_fname_a:          ; A = LOAD_AS_SOURCE: 1 loads the way F6 does
    sta LOAD_AS_SOURCE
load_body:
    ; IS_BASIC / IS_NEW_FILE are set by each success path below, never
    ; before: a failed load must leave the current document's flags alone.

    ; ---- User file load via OPEN/CHRIN ----
    ; Our save path writes raw bytes via OPEN/CHKOUT/CHROUT with no PRG
    ; header (the file is a SEQ-style raw byte stream).  We must read it
    ; back symmetrically — Kernal LOAD ($FFD5) consumes the first 2 bytes
    ; of the file as a "load address" header, which would mangle text
    ; files where those bytes are real content.
    ;
    ; Fastloader cartridges (Action Replay, Final Cartridge III, SS5,
    ; JiffyDOS) hook LOAD, not OPEN/CHRIN.  So we lose fastloader speedup
    ; on user file loads — but correctness wins over speed, and most user
    ; source files are small (a few KB) so this is fine in practice.
    ; Module loads (which DO have proper PRG headers) still use LOAD and
    ; benefit from fastloader acceleration.

    ; BUF_PTR = work_buf from the start: the error path tells "nothing
    ; read yet" from "failed part-way" by it.
    lda #<work_buf
    sta BUF_PTR
    lda #>work_buf
    sta BUF_PTR+1

    ; ---- SETLFS: LA=IO_LA, device=SETTING_DRIVE, SA=2 (open SEQ-style) ----
    lda #IO_LA
    ldx SETTING_DRIVE
    ldy #2
    jsr SETLFS

    ; ---- SETNAM ----
    ; F6 (LOAD_AS_SOURCE=1): open as SEQ via "<name>,S,R" so genuine SEQ source
    ; files open. F3 (=0): bare name, which opens PRG files as before.
    lda LOAD_AS_SOURCE
    bne @name_seq
    lda FNAME_LEN
    ldx #<FNAME_BUF
    ldy #>FNAME_BUF
    jsr SETNAM
    jmp @name_done
@name_seq:
    jsr build_load_name             ; IO_NAME_BUF = "<FNAME_BUF>,S,R"
    lda IO_NAME_BUF_LEN
    ldx #<IO_NAME_BUF
    ldy #>IO_NAME_BUF
    jsr SETNAM
@name_done:

    ; ---- OPEN ----
    ; The Kernal registers the logical file before the serial OPEN can fail
    ; (DEVICE NOT PRESENT etc.), so a failed OPEN must still CLOSE IO_LA or
    ; every later load/save fails with FILE OPEN for the rest of the session.
    jsr OPEN
    bcc :+
    jmp @close_err
:
    ; Check drive status after OPEN
    jsr READST
    beq :+
    jmp @close_err
:
    ; ---- CHKIN: redirect input from our file ----
    ldx #IO_LA
    jsr CHKIN
    bcc :+
    jmp @close_err
:
    ; ---- Read bytes into work_buf (BUF_PTR set above) ----
    ; ST is checked once up front (an empty file / immediate EOF or error
    ; reads nothing). The loop only comes back round when the READST after
    ; CHRIN returned 0, and nothing in between touches ST, so re-reading it
    ; at the top of each pass would always see 0.
    jsr READST
    bne @read_done              ; EOF or error before the first byte
@read_loop:
    jsr CHRIN                   ; A = next byte

    ; Some drives set EOF on the byte that holds valid data, so check
    ; status AFTER read and still store the byte if EOF is set.  Any
    ; status bit other than EOF means CHRIN returned junk — a missing
    ; file OPENs fine on serial drives and only surfaces here, as a
    ; read timeout ($02).  Treat that as an error instead of storing
    ; the junk byte and "succeeding".
    pha
    jsr READST
    beq @read_ok                ; ST=0 → normal byte
    and #$BF                    ; ignore EOF bit; anything left = error
    beq @read_eof_with_byte     ; pure EOF → keep the final byte
    pla                         ; discard the junk byte
    jmp @close_err

@read_ok:
    pla

    ; Store byte
    ldy #0
    sta (BUF_PTR),y

    ; Advance BUF_PTR
    inc BUF_PTR
    bne :+
    inc BUF_PTR+1
:
    ; Bounds check — don't overflow work_buf
    lda BUF_PTR+1
    cmp #>work_buf_end
    bcc @read_loop
    lda BUF_PTR
    cmp #<work_buf_end
    bcc @read_loop
    ; Buffer full and the file is still coming (the drive flags EOF WITH
    ; the last byte, which goes through @read_eof_with_byte instead).
    ; Loading the first 24 K as if it were the file left a clean, named
    ; document whose next save replaced the original with the stump:
    ; say so, and keep what arrived as an unnamed, unsaved document.
    jsr CLRCHN
    lda #IO_LA
    jsr CLOSE
    jsr show_too_big
    jmp @partial

@read_eof_with_byte:
    pla                         ; restore final byte
    ldy #0
    sta (BUF_PTR),y
    inc BUF_PTR
    bne @read_done
    inc BUF_PTR+1

@read_done:
    jsr CLRCHN
    lda #IO_LA
    jsr CLOSE

    ; BUF_PTR now one past the last loaded byte.
    ; Every success path below starts as an existing, clean, plain-text
    ; document with content = [work_buf..BUF_PTR), gap = [BUF_PTR..work_buf_end)
    ; (MODDET reads the gap to find where the tokenized bytes end). Only the
    ; BASIC path then flips IS_BASIC.
    lda #0
    sta IS_BASIC
    sta IS_NEW_FILE         ; it's an existing file
    sta IS_DIRTY            ; freshly loaded — not dirty
    jsr gap_at_buf_ptr

    ; F6 source load: skip all PRG detection — the file is text by request.
    lda LOAD_AS_SOURCE
    bne @load_viewport
    ; Check first two bytes of work_buf for PRG load address $0801 ($01 $08).
    lda work_buf+0
    cmp #$01
    bne @not_basic
    lda work_buf+1
    cmp #$08
    bne @not_basic

    ; It's a BASIC PRG. Set flag and run MODDET to detokenize into plain text.
    lda #$FF
    sta IS_BASIC
    jsr load_run_moddet     ; detokenizes work_buf in place; sets GAP from MOD_NEW_END
    bcc @load_viewport
    ; No listing: MODDET could not be loaded (the module loader has said
    ; so), or the listing does not fit the buffer.  The buffer holds token
    ; bytes or half a listing — showing that as a BASIC document under the
    ; file's name invited a save that tokenized garbage over the original.
    ; The file on disk is untouched; start an empty document instead.
    lda MOD_STATUS
    cmp #$01
    bne :+
    jsr show_too_big        ; MODDET ran out of room
:   jsr new_file_reset
    jmp @done

@not_basic:
    ; Detect binary PRG vs text from the first two bytes (load_is_binary).
    jsr load_is_binary
    bcc @load_viewport      ; text file, skip MODDIS

    ; Binary PRG: run MODDIS to disassemble into assembly source text.
    jsr load_run_moddis

@load_viewport:
    ; Reset viewport to top of file
    lda #<work_buf
    sta TOP_LINE
    lda #>work_buf
    sta TOP_LINE+1
    lda #0
    sta LEFT_COL
    sta CURSOR_ROW
    sta CURSOR_COL
    jmp @done

@close_err:
    jsr READST
    sta IO_STATUS
    jsr CLRCHN
    lda #IO_LA
    jsr CLOSE
    jsr show_io_error
    ; Nothing read yet (the usual case: a mistyped name fails on the first
    ; byte): the document is untouched, so just give it its name back.
    lda BUF_PTR
    cmp #<work_buf
    bne @partial
    lda BUF_PTR+1
    cmp #>work_buf
    bne @partial
    jsr prompt_restore_fname
    jmp @done
@partial:
    ; The read failed part-way: the old text is already overwritten. Keep
    ; what arrived as an unnamed, unsaved text document, so a save asks
    ; for a name instead of writing a truncated copy over either file.
    lda #0
    sta IS_BASIC
    sta FNAME_LEN
    lda #$FF
    sta IS_NEW_FILE
    sta IS_DIRTY
    jsr gap_at_buf_ptr
    lda #<work_buf
    sta TOP_LINE
    lda #>work_buf
    sta TOP_LINE+1
    lda #0
    sta LEFT_COL
    sta CURSOR_ROW
    sta CURSOR_COL

@done:
    jsr render_status
    jsr ensure_cursor_visible
    jsr render_viewport
    jsr draw_cursor
    rts

; ============================================================================
; do_save_file — F5 handler
; ============================================================================

do_save_file:
    ; The cursor IS the gap, and saving closes the gap up (below): remember
    ; where the cursor is so @done can put it back.  Compacting only moves
    ; the text AFTER the cursor, so its address stays good.
    lda GAP_START
    sta SAVE_CUR
    lda GAP_START+1
    sta SAVE_CUR+1
    lda CURSOR_ROW
    sta SAVE_ROW

    ; ---- Compact gap so content is contiguous ----
    jsr compact_gap                 ; TXT_PTR = one-past-end of content

; ---- Ensure content ends with CR ----
    lda TXT_PTR
    cmp #<work_buf
    bne @check_last_cr
    lda TXT_PTR+1
    cmp #>work_buf
    beq @no_append_cr           ; empty buffer

@check_last_cr:
    ; Read byte at TXT_PTR-1 using Y offset trick: set ptr to TXT_PTR-1
    ; Use TMP as the peek pointer to avoid corrupting TXT_PTR
    lda TXT_PTR
    sta TMP
    lda TXT_PTR+1
    sta TMP+1
    lda TMP
    bne :+
    dec TMP+1
:   dec TMP
    ldy #0
    lda (TMP),y                 ; read last byte — TMP untouched after this
    cmp #PET_CR
    beq @no_append_cr
    lda TXT_PTR+1               ; buffer exactly full: no room for the CR,
    cmp #>work_buf_end          ; and writing it would land past the end
    bne :+
    lda TXT_PTR
    cmp #<work_buf_end
    beq @no_append_cr
:   lda #PET_CR
    ldy #0
    sta (TXT_PTR),y
    inc TXT_PTR
    bne @no_append_cr
    inc TXT_PTR+1

@no_append_cr:
    ; Re-open gap at end of compacted content (IO_END = content end too)
    ldx TXT_PTR
    lda TXT_PTR+1
    stx IO_END_LO
    sta IO_END_HI
    jsr gap_at_xa

    ; ---- If new file, ask BASIC or plain text? ----
    lda IS_NEW_FILE
    beq @skip_basic_prompt          ; $00 = not new, IS_BASIC already set
    jsr prompt_basic_or_text        ; sets IS_BASIC; C=1 if cancelled
    bcc @skip_basic_prompt
    jmp @done

@skip_basic_prompt:

    ; ---- Prompt for filename ----
    lda IS_NEW_FILE
    beq @have_name
    lda #0
    sta FNAME_LEN
@have_name:
    lda #1
    sta PROMPT_IS_SAVE

    lda #<prompt_lbl_save
    sta LPTR
    lda #>prompt_lbl_save
    sta LPTR+1
    jsr draw_filename_prompt        ; C=1 → cancelled
    bcc :+
    jmp @done
:
    ; ---- Build "@0:<filename>" in IO_NAME_BUF ----
    jsr build_save_name             ; A = total length

    ; ---- If BASIC, tokenize before writing ----
    lda IS_BASIC
    beq @skip_tokenize
    jsr save_run_modtok
    lda MOD_STATUS
    cmp #$02
    bne @tok_err
    lda MOD_NEW_END_LO
    sta IO_END_LO
    lda MOD_NEW_END_HI
    sta IO_END_HI
    jmp @skip_tokenize
@tok_err:
    jsr show_io_error
    jmp @restore_gap

@skip_tokenize:

    ; ---- SETLFS: LA=IO_LA, device=SETTING_DRIVE, SA=1 (write) ----
    lda #IO_LA
    ldx SETTING_DRIVE
    ldy #1
    jsr SETLFS

    ; ---- SETNAM with "@0:<filename>" ----
    lda IO_NAME_BUF_LEN
    ldx #<IO_NAME_BUF
    ldy #>IO_NAME_BUF
    jsr SETNAM

    ; ---- OPEN ----
    jsr OPEN
    bcc :+
    jmp @close_err                  ; LFN is registered even when OPEN fails
:
    jsr READST
    beq :+
    jmp @close_err
:
    ; ---- CHKOUT: redirect output to our file ----
    ldx #IO_LA
    jsr CHKOUT
    bcc :+
    jmp @close_err
:

    ; ---- Write bytes from work_buf to content end ----
    lda #<work_buf
    sta BUF_PTR
    lda #>work_buf
    sta BUF_PTR+1

@write_loop:
    lda BUF_PTR
    cmp IO_END_LO
    bne @write_byte
    lda BUF_PTR+1
    cmp IO_END_HI
    beq @write_done

@write_byte:
    ldy #0
    lda (BUF_PTR),y
    jsr CHROUT

    ; Check status after write
    jsr READST
    bne @write_err

    inc BUF_PTR
    bne @write_loop
    inc BUF_PTR+1
    jmp @write_loop

@write_err:
    sta IO_STATUS
    jsr CLRCHN
    lda #IO_LA
    jsr CLOSE
    jsr show_io_error
    jmp @recover_text

@write_done:
    jsr CLRCHN
    lda #IO_LA
    jsr CLOSE

    ; A serial drive reports write protect, disk full and the like only on
    ; its error channel — OPEN, CHROUT and READST all look clean. Ask it
    ; before calling the file saved.
    jsr drive_error
    bcc :+
    jsr show_io_error
    jmp @recover_text               ; IS_DIRTY stays set
:
    lda #0
    sta IS_NEW_FILE
    sta IS_DIRTY

    lda IS_BASIC
    beq @done
    jsr save_redetokenize
    jmp @done

@restore_gap:
    ; Tokenize failed — restore gap pointers to plain-text content end
    ldx TXT_PTR
    lda TXT_PTR+1
    jsr gap_at_xa
    jmp @done

@close_err:
    jsr CLRCHN
    lda #IO_LA
    jsr CLOSE
    jmp @show_err

@io_err:
@show_err:
    jsr READST
    sta IO_STATUS
    jsr show_io_error
    ; fall through to @recover_text

@recover_text:
    ; Every error label below @skip_tokenize can only be reached after a
    ; BASIC buffer has been tokenized in place.  A failed save must not
    ; leave the user editing raw token bytes, so detokenize back to text.
    lda IS_BASIC
    beq @done
    jsr save_redetokenize

@done:
    jsr save_restore_cursor         ; every exit: saved, failed or cancelled
    jsr render_status
    jsr render_viewport
    jsr draw_cursor
    rts

; ----------------------------------------------------------------------------
; save_restore_cursor — put the cursor back where it was before the save
; closed the gap (SAVE_CUR / SAVE_ROW, set at do_save_file), on the same
; screen row.  Every path through do_save_file left the gap at the END of
; the text, so F5 — even a cancelled one — moved the cursor there; in a
; text file the screen still showed it in the old place and the next key
; typed at the end of the document.
; A BASIC save rebuilds the text (MODTOK, MODDET), so there the position
; is the same offset into the listing — the same spot unless something
; ahead of it changed length ('?' comes back as PRINT).  If the document
; is now shorter than that offset, the cursor stays at its end.
; Clobbers: A, X, Y, TXT_PTR, TMP.
; ----------------------------------------------------------------------------

save_restore_cursor:
@slide:
    lda SAVE_CUR                    ; gap still right of the old cursor?
    cmp GAP_START
    lda SAVE_CUR+1
    sbc GAP_START+1
    bcs @placed
    jsr cursor_left
    jmp @slide
@placed:
    lda SAVE_ROW
    jmp anchor_cursor_row           ; tail call: TOP_LINE, CURSOR_ROW/COL

; ----------------------------------------------------------------------------
; save_redetokenize — after a BASIC save attempt (successful or failed), run
; MODDET to restore work_buf to plain text.  do_save_file's exit puts the
; cursor and the viewport back (save_restore_cursor).
; On return: GAP_START set from MOD_NEW_END, GAP_END = work_buf_end (moddet).
; ----------------------------------------------------------------------------

save_redetokenize:
    jsr load_run_moddet
    bcc @text_back
    ; The text did not come back (MODDET missing from the program disk;
    ; MODTOK has already checked that the listing fits).  The buffer still
    ; holds the tokenized program.
    lda IS_DIRTY
    bne :+
    jmp new_file_reset      ; it was saved: start empty rather than show tokens
:   ; The save failed too, so these bytes are the only copy.  Keep them as
    ; an unnamed raw document: saved as it stands (answer N to "BASIC?")
    ; it is the tokenized PRG.
    lda #0
    sta IS_BASIC
    sta FNAME_LEN
@text_back:
    rts

; ============================================================================
; load_run_moddet — auto-detokenize work_buf after loading a BASIC PRG.
;
; Populates the module parameter block and calls MODDET (module index 0).
; On return: C=0 and GAP_START set from MOD_NEW_END, GAP_END = work_buf_end;
; or C=1 if there is no listing (MOD_STATUS says why: $01 = MODDET ran out
; of room, anything else = it never ran).  The gap is then left where the
; caller put it — it used to be moved to BUF_PTR, which on the save path
; is not the content end at all — and the caller decides what the buffer
; is now.
; Clobbers: A, X, Y, LPTR, MOD_* params.
; ============================================================================

load_run_moddet:
    ldx #4                          ; module index 4 = MODDET (hidden module)
    jsr run_module_by_index
    lda MOD_STATUS
    cmp #$02
    bne @failed

    ; Set gap from detokenized content end
    ldx MOD_NEW_END_LO
    lda MOD_NEW_END_HI
    jsr gap_at_xa
    clc
    rts

@failed:
    sec
    rts

; ============================================================================
; load_run_moddis — disassemble binary content in work_buf to assembly source.
;
; Calls MODDIS (module index 1) which reads the PRG binary starting at
; work_buf, disassembles it, and writes assembly source text back.
; On success: GAP_START set from MOD_NEW_END, GAP_END = work_buf_end.
; On failure: the raw bytes stay as text, gap at BUF_PTR.
; Clobbers: A, X, Y, LPTR, MOD_* params.
; ============================================================================

load_run_moddis:
    ldx #1                          ; module index 1 = MODDIS
    jsr run_module_by_index
    ; Either way the buffer is no longer the file's own bytes as text —
    ; forget the name, so F5 can't put a listing over the binary just by
    ; accepting the name the save prompt would offer.
    lda #0
    sta FNAME_LEN
    lda MOD_STATUS
    cmp #$02
    bne @moddis_plain

    ; run_module_by_index already put the gap at MOD_NEW_END..work_buf_end:
    ; the disassembly is the whole document and the rest is free space, the
    ; same as after a BASIC load.
    rts

@moddis_plain:
    ; Fallback: the raw bytes stay as text, gap at BUF_PTR.
    ; fall through to gap_at_buf_ptr (tail call)

; ============================================================================
; gap_at_buf_ptr — GAP_START = BUF_PTR, GAP_END = work_buf_end.
; gap_at_xa      — GAP_START = X (lo) / A (hi), GAP_END = work_buf_end.
; Clobbers: A (and X for gap_at_buf_ptr).
; ============================================================================

gap_at_buf_ptr:
    ldx BUF_PTR
    lda BUF_PTR+1
gap_at_xa:
    stx GAP_START
    sta GAP_START+1
    lda #<work_buf_end
    sta GAP_END
    lda #>work_buf_end
    sta GAP_END+1
    rts

; ============================================================================
; save_run_modtok — auto-tokenize work_buf before writing a BASIC save.
;
; Populates the module parameter block and calls MODTOK (module index 1).
; On return: MOD_NEW_END holds the end of the tokenized bytes in work_buf.
; MOD_STATUS = $02 on success, $01 on error.
; The gap buffer is NOT updated — caller restores it after the disk write.
; Clobbers: A, X, Y, LPTR, FNAME_BUF, FNAME_LEN, MOD_* params.
; ============================================================================

save_run_modtok:
    ; The gap must be compacted before this call (do_save_file already did it).
    ; GAP_START currently = IO_END = content end after compact_gap.
    ; We need to tell MODTOK where the content ends via MOD_GAP_START.
    ldx #5                          ; module index 5 = MODTOK (hidden module)
    jmp run_module_by_index         ; tail call — RTS from there returns to caller

; ============================================================================
; prompt_basic_or_text — show "BASIC (Y/N)?" on status bar for new files.
;
; Sets IS_BASIC ($FF=yes, $00=no) based on keypress.
; On exit: C=0 confirmed, C=1 cancelled (STOP key).
; Clobbers: A, Y.
; ============================================================================

prompt_basic_or_text:
    ; Print "BASIC (Y/N)?" in screen codes on status row
    ldy #0
@lbl:
    lda basic_yn_text,y
    beq @wait
    sta STATUS_ROW,y
    lda #DEFAULT_STATUS_COLOR
    sta COLOR,y
    iny
    jmp @lbl

@wait:
    jsr GETIN
    beq @wait

    cmp #PET_STOP
    beq @cancel

    ; 'Y' in PETSCII = $59 (uppercase), also accept $79 (shifted)
    cmp #'Y'
    beq @yes
    cmp #'y'
    beq @yes

    ; 'N' = $4E
    cmp #'N'
    beq @no
    cmp #'n'
    beq @no

    jmp @wait                       ; any other key: keep waiting

@yes:
    lda #$FF
    sta IS_BASIC
    lda #0
    sta IS_NEW_FILE
    clc
    rts

@no:
    lda #0
    sta IS_BASIC
    sta IS_NEW_FILE
    clc
    rts

@cancel:
    sec
    rts

; "BASIC (Y/N)?" in screen codes
basic_yn_text:
    .byte $02,$01,$13,$09,$03,$20,$28,$19,$2F,$0E,$29,$3F, 0

; ============================================================================
; compact_gap — copy [GAP_END..work_buf_end) down to GAP_START.
; Returns new content-end in TXT_PTR.
; Clobbers: TXT_PTR, BUF_PTR, A, Y
; ============================================================================

compact_gap:
    lda GAP_END
    sta TXT_PTR
    lda GAP_END+1
    sta TXT_PTR+1

    lda GAP_START
    sta BUF_PTR
    lda GAP_START+1
    sta BUF_PTR+1

@loop:
    lda TXT_PTR
    cmp #<work_buf_end
    bne @byte
    lda TXT_PTR+1
    cmp #>work_buf_end
    beq @done

@byte:
    ldy #0
    lda (TXT_PTR),y
    sta (BUF_PTR),y
    inc TXT_PTR
    bne :+
    inc TXT_PTR+1
:   inc BUF_PTR
    bne @loop
    inc BUF_PTR+1
    jmp @loop

@done:
    lda BUF_PTR
    sta TXT_PTR
    lda BUF_PTR+1
    sta TXT_PTR+1
    rts

; ============================================================================
; build_save_name — write "@0:<FNAME_BUF>" into IO_NAME_BUF.
; Stores total length in IO_NAME_BUF_LEN and returns it in A.
; ============================================================================

build_save_name:
    lda #'@'
    sta IO_NAME_BUF+0
    lda #'0'
    sta IO_NAME_BUF+1
    lda #':'
    sta IO_NAME_BUF+2
    ldy #0
@cp:
    cpy FNAME_LEN
    beq @done
    lda FNAME_BUF,y
    sta IO_NAME_BUF+3,y
    iny
    jmp @cp
@done:
    tya
    clc
    adc #3
    sta IO_NAME_BUF_LEN
    rts

; ============================================================================
; build_load_name — write "<FNAME_BUF>,S,R" into IO_NAME_BUF for a SEQ read.
; Used by the F6 "load source" path so genuine SEQ files open (a bare name with
; SA 2 will not match a SEQ file). No "@0:" prefix — that is a save directive.
; Stores total length in IO_NAME_BUF_LEN and returns it in A.
; ============================================================================

build_load_name:
    ldy #0
@cp:
    cpy FNAME_LEN
    beq @suffix
    lda FNAME_BUF,y
    sta IO_NAME_BUF,y
    iny
    jmp @cp
@suffix:
    tya
    tax                             ; X = name length = write index
    ldy #0
@sfx:
    lda load_src_suffix,y
    sta IO_NAME_BUF,x
    inx
    iny
    cpy #4
    bne @sfx
    stx IO_NAME_BUF_LEN             ; total = namelen + 4
    txa
    rts

load_src_suffix:
    .byte ",S,R"                    ; SEQ, read

; ============================================================================
; draw_filename_prompt
; On entry: LPTR → 6-byte screen-code label.
; On exit:  C=0 confirmed, C=1 cancelled.
; Uses Y as column index throughout — petscii_to_screen only clobbers A.
; ============================================================================

draw_filename_prompt:
    ldy #0
@lbl:
    lda (LPTR),y
    sta STATUS_ROW,y
    lda #DEFAULT_STATUS_COLOR
    sta COLOR,y
    iny
    cpy #6
    bne @lbl

    ; Blank cols 6..39
    ldy #PROMPT_NAME_COL
@blank:
    lda #$20
    sta STATUS_ROW,y
    lda #DEFAULT_STATUS_COLOR
    sta COLOR,y
    iny
    cpy #COLS
    bne @blank

    jsr prompt_draw_name

@flush:
    jsr GETIN
    bne @flush

@inp:
    lda JIFFY_LO
    and #PROMPT_BLINK_MASK
    beq @cur_off
    lda #$20 | $80
    jmp @cur_draw
@cur_off:
    lda #$20
@cur_draw:
    ldy FNAME_LEN
    sta STATUS_ROW + PROMPT_NAME_COL,y

    jsr GETIN
    beq @inp

    cmp #PET_CR
    beq @confirm

    cmp #PET_STOP
    beq @cancel

    cmp #$14                        ; INST/DEL
    bne @try_char
    lda FNAME_LEN
    beq @inp
    ldy FNAME_LEN
    dey
    lda #$20
    sta STATUS_ROW + PROMPT_NAME_COL,y
    sta COLOR + PROMPT_NAME_COL,y
    dec FNAME_LEN
    jmp @inp

@try_char:
    ; Printable PETSCII only ($20-$7F, $A0-$FF): an F-key or a colour code
    ; ($80-$9F) used to go into the name.
    cmp #$20
    bcc @inp
    cmp #$80
    bcc :+
    cmp #$A0
    bcc @inp
:   ldy FNAME_LEN
    cpy #PROMPT_MAX_LEN
    beq @inp
    sta FNAME_BUF,y
    jsr petscii_to_screen
    sta STATUS_ROW + PROMPT_NAME_COL,y
    lda #DEFAULT_STATUS_COLOR
    sta COLOR + PROMPT_NAME_COL,y
    inc FNAME_LEN
    jmp @inp

@confirm:
    ldy FNAME_LEN
    beq @inp                        ; no name yet: RETURN does nothing
    lda #$20
    sta STATUS_ROW + PROMPT_NAME_COL,y
    clc
    rts

@cancel:
    sec
    rts

; ============================================================================
; prompt_draw_name — paint FNAME_BUF onto status row name field.
; Uses Y as column index throughout.
; ============================================================================

prompt_draw_name:
    ldy #0
@draw:
    cpy FNAME_LEN
    beq @pad
    lda FNAME_BUF,y
    jsr petscii_to_screen
    sta STATUS_ROW + PROMPT_NAME_COL,y
    lda #DEFAULT_STATUS_COLOR
    sta COLOR + PROMPT_NAME_COL,y
    iny
    jmp @draw
@pad:
    cpy #PROMPT_MAX_LEN
    beq @done
    lda #$20
    sta STATUS_ROW + PROMPT_NAME_COL,y
    lda #DEFAULT_STATUS_COLOR
    sta COLOR + PROMPT_NAME_COL,y
    iny
    jmp @pad
@done:
    rts

; ============================================================================
; show_io_error — "I/O ERROR" on status row ~1.5 s.
; ============================================================================

show_too_big:                       ; "FILE TOO LARGE", same display
    ldx #too_big_text - io_error_text
    bne show_msg_x                  ; (always)
show_io_error:
    ldx #0
show_msg_x:
    ldy #0
@wr:
    lda io_error_text,x
    beq @wait
    sta STATUS_ROW,y
    lda #2
    sta COLOR,y
    inx
    iny
    bne @wr                         ; (always)
@wait:
    lda JIFFY_LO
    clc
    adc #90
    sta IO_SCRATCH
@spin:
    lda JIFFY_LO
    cmp IO_SCRATCH
    bne @spin
    rts

io_error_text:
    .byte $09,$2F,$0F,$20,$05,$12,$12,$0F,$12,$20, 0
too_big_text:
    ; "FILE TOO LARGE" padded to cover a "LOAD: " prompt and its 16-char name
    .byte $06,$09,$0C,$05,$20,$14,$0F,$0F,$20,$0C,$01,$12,$07,$05
    .byte $20,$20,$20,$20,$20,$20,$20,$20, 0

; ============================================================================
; load_is_binary — C=1 if the bytes just loaded to work_buf..BUF_PTR start
; with a PRG load address rather than text.
;
; Text the editor saves holds printable PETSCII and CR, nothing else, so a
; control byte other than CR ($00-$1F, $80-$9F) in either of the first two
; positions means a load address.  The old test was "first byte < $20",
; which took a document that starts with an empty line (CR) for a binary
; and disassembled it.  Looking at both bytes also catches a binary whose
; address has a printable lo byte ($0820, $8040, ...).
; Clobbers: A, X.
; ============================================================================

load_is_binary:
    lda BUF_PTR
    sec
    sbc #<work_buf
    tax                             ; X = length, if under 256
    lda BUF_PTR+1
    sbc #>work_buf
    beq :+
    ldx #2                          ; 256 bytes or more: both are there
:   cpx #1
    bcc @done                       ; empty file: text (C=0)
    lda work_buf
    jsr @is_ctl
    bcs @done
    cpx #2
    bcc @done                       ; one byte, and it was text (C=0)
    lda work_buf+1
@is_ctl:
    cmp #PET_CR
    beq @text
    cmp #$20
    bcc @bin
    cmp #$80
    bcc @text
    cmp #$A0
    bcs @text
@bin:
    sec
    rts
@text:
    clc
@done:
    rts

; ============================================================================
; drive_error — read the drive's error channel after a write.
; Returns C=1 if the status code is 20 or above (an error), C=0 for 00-19.
; A drive that can't be asked counts as OK: the write path already checked
; ST for that. Clobbers A, X, Y, IO_SCRATCH.
; ============================================================================

DS_LA = 15                      ; logical file for the error channel

drive_error:
    lda #'0'
    sta IO_SCRATCH
    lda #0
    jsr SETNAM                  ; no name: just open the channel
    lda #DS_LA
    ldx SETTING_DRIVE
    ldy #15
    jsr SETLFS
    jsr OPEN
    bcs @close
    ldx #DS_LA
    jsr CHKIN
    bcs @close
    jsr CHRIN                   ; tens digit of the status code
    sta IO_SCRATCH
@close:
    jsr CLRCHN
    lda #DS_LA
    jsr CLOSE
    lda IO_SCRATCH
    cmp #'2'                    ; C=1 for codes 20-99
    rts

; ============================================================================
; petscii_to_screen — clobbers A only. Y and X preserved.
; ============================================================================

petscii_to_screen:
    cmp #$40
    bcc @keep
    cmp #$60
    bcc @sub40
    cmp #$80
    bcc @sub20
    and #$7F
    rts
@keep:  rts
@sub40: sec
        sbc #$40
        rts
@sub20: sec
        sbc #$20
        rts

; ============================================================================
; Prompt labels — 6 bytes each, screen codes
; ============================================================================

prompt_lbl_load:
    .byte $0C,$0F,$01,$04,$3A,$20   ; "LOAD: "

prompt_lbl_save:
    .byte $13,$01,$16,$05,$3A,$20   ; "SAVE: "

; ============================================================================
; Additional BSS variable — add to .segment "BSS" in editor.asm:
;   IO_NAME_BUF_LEN: .res 1
; ============================================================================
