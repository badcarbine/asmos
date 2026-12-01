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

%macro api 1
    call [r15 + API_%1]
%endmacro
