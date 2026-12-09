; =============================================================================
;  asmos.inc - write programs for AsmOS
;
;  Start your program with:   %include "asmos.inc"
;  Build it with:             nasm -f bin myprog.asm -o myprog.bin
;  Copy myprog.bin to the USB stick and type:   run myprog.bin [arguments]
;
;  On entry:  R15 = API table (keep it, or save and restore it)
;             RSI = the arguments typed after the file name (zero-terminated)
;  Finish with RET; RAX is the exit code (0 = success).
;
;  Call the system with   api NAME   after putting arguments in registers.
;  Every API call preserves all registers except RAX (SCREEN_SIZE, TEXT_SIZE
;  and LOAD_FILE also set RDX). Your code runs in 64-bit mode and is loaded
;  at an unknown address, so use RIP-relative addressing, e.g.
;  lea rdi, [message]   ("default rel" is on).
;  With an index register, load the address first:
;      lea rbx, [table]
;      mov al, [rbx + rcx]
;  ([table + rcx] silently becomes a fixed address that is wrong here.)
;  If the program crashes (bad memory access, divide by zero, ...), AsmOS
;  catches it and shows where in the file it happened.
; =============================================================================
bits 64
default rel
org 0
    db 'ASMOSPRG'               ; marks the file as an AsmOS program

API_PUTC         equ 0          ; RDI = character
API_PUTS         equ 8          ; RDI = address of a zero-terminated string
API_PRINT_DEC    equ 16         ; RDI = unsigned number, printed in decimal
API_PRINT_HEX    equ 24         ; RDI = number, printed as 0x + 16 hex digits
API_GETKEY       equ 32         ; -> RAX = key (waits). Enter = 10, Backspace = 8
API_KEY          equ 40         ; -> RAX = key, or 0 if none was pressed
API_COLOR        equ 48         ; RDI = text colour, 0xRRGGBB
API_PIXEL        equ 56         ; RDI = x, RSI = y, RDX = colour
API_RECT         equ 64         ; RDI = x, RSI = y, RDX = width, RCX = height, R8 = colour
API_CLEAR_SCREEN equ 72         ; fill the whole screen with black
API_SCREEN_SIZE  equ 80         ; -> RAX = width, RDX = height (pixels)
API_SLEEP        equ 88         ; RDI = milliseconds
API_EXIT         equ 96         ; RDI = exit code; ends the program from anywhere
API_CLEAR_TEXT   equ 104        ; clear the terminal window
API_SYSTEM_TABLE equ 112        ; -> RAX = the UEFI system table (ACPI, SMBIOS, ...)
API_TEXT_SIZE    equ 120        ; -> RAX = terminal columns, RDX = rows
API_LOAD_FILE    equ 128        ; RDI = path -> RAX = file in memory (zero-terminated)
                                ;   and RDX = size, or RAX = 0 if it can't be read.
                                ;   Freed automatically when the program ends.
API_ALLOC_DMA    equ 136        ; RDI = bytes -> RAX = page-aligned memory below
                                ;   4 GB for device DMA (0 if none). Not freed,
                                ;   so a device still writing to it is harmless.

; Themed user interface: the desktop's look, including the Kaleidoscope
; scheme in use. These draw into a hidden buffer; UI_FLUSH shows a part of
; it. A program that uses them returns to the terminal without "press a key".
API_UI_DESKTOP   equ 144        ; the desktop background, whole screen
API_UI_FRAME     equ 152        ; RDI = window: +0 x, +4 y, +8 w, +12 h (all
                                ;   it covers), +16 title (dq), +24 focus (dd)
                                ;   -> content area at +28 x, +32 y, +36 w, +40 h
API_UI_BAR       equ 160        ; RDI = y, RSI = height, RDX = 0 top / 1 bottom
                                ;   bar across the screen -> RAX = text colour
API_UI_TEXT      equ 168        ; RDI = x, RSI = y, RDX = text, RCX = most
                                ;   characters, R8 = colour, R9 = background
                                ;   or -1 for none (8x16 font)
API_UI_BIG       equ 176        ; RDI = x, RSI = y, RDX = text, RCX = scale,
                                ;   R8 = colour (the font, enlarged)
API_UI_FLUSH     equ 184        ; RDI = x, RSI = y, RDX = w, RCX = h: show it
API_UI_COLORS    equ 192        ; RDI = 64-byte buffer <- the look's colours
                                ;   (+0 text, +4 highlight, +8 dim, +12 program,
                                ;   +16 mark, +20 panel, +24 selection, +28 its
                                ;   inactive form, +32 selected text, +36 line,
                                ;   +40 track, +44 thumb, +48 thumb light,
                                ;   +52 big digits, +56 their shadow,
                                ;   +60 scheme in use) -> RAX = scheme in use
API_KEY_FULL     equ 200        ; -> RAX = 0 (no key) or scan code << 16 | char
                                ;   (F1-F10 = scan 11-20, Esc 23, arrows 1-4,
                                ;   PgUp 9, PgDn 10; Tab = char 9, Enter 13)
API_THEME_LIST   equ 208        ; kept for old programs: -> RAX = 0, RDX = 0
                                ;   (Syzygy is the only look, nothing to list)
API_THEME_APPLY  equ 216        ; kept for old programs: -> RAX = error text
                                ;   (the look cannot be changed)
API_UI_BUTTON    equ 224        ; RDI = x, RSI = y, RDX = text, RCX = width (0 =
                                ;   fit the text), R8 = 0 normal, 1 pressed /
                                ;   selected, 2 dimmed, R9 = height (0 = 20)
                                ;   -> RAX = width. Syzygy's push button
API_UI_PROGRESS  equ 232        ; RDI = x, RSI = y, RDX = width, RCX = filled
                                ;   part 0..1000, R8 = height (0 = 14).
                                ;   Syzygy's progress bar
API_UI_MENUBAR   equ 240        ; RDI = titles after "AsmOS" (strings one after
                                ;   the other, an empty one ends them; 0 =
                                ;   none), RSI = text on the right (0 = none)
                                ;   -> RAX = bar height, RDX = text colour,
                                ;   RCX = x after the titles. The menu bar every
                                ;   AsmOS screen has
API_UI_DESKTOP_RECT equ 256     ; RDI = x, RSI = y, RDX = w, RCX = h: the
                                ;   desktop pattern over that rectangle only
API_TEXT_CURSOR  equ 248        ; -> RAX = x, RDX = y of the text cursor (pixels,
                                ;   top left of its 8x16 cell), RCX = pixels
                                ;   left on the line

%macro api 1
    call [r15 + API_%1]
%endmacro
