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
API_THEME_LIST   equ 208        ; -> RAX = scheme files found, RDX = count;
                                ;   320 bytes each: +0 path, +264 name offset
API_THEME_APPLY  equ 216        ; RDI = scheme file path (0 = built-in look),
                                ;   RSI = scheme number in it (-1 = next)
                                ;   -> RAX = 0, RDX = its name; or RAX = error
API_IMAGE_HANDLE equ 224        ; -> RAX = AsmOS's UEFI image handle (for
                                ;   OpenProtocol's agent handle)
API_DESKTOP_NEXT equ 232        ; when this program ends, open the desktop
                                ;   (file manager) instead of the terminal
API_NET_REPORT   equ 240        ; RDI = one line of status for the AsmOS
                                ;   Netboot app -> RAX = 0, or 1 if AsmOS was
                                ;   not started from the network

API_NET_SIZE     equ 248        ; RDI = model name (e.g. "qwen3coder-q3k.gguf")
                                ;   -> RAX = its size on the AsmOS Netboot
                                ;   app's Mac, or -1
API_NET_READ     equ 256        ; RDI = model name, RSI = offset, RDX = length,
                                ;   RCX = buffer -> RAX = 0, or an error

%macro api 1
    call [r15 + API_%1]
%endmacro
