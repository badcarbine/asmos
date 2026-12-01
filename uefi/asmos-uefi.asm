; =============================================================================
;  AsmOS for UEFI - a tiny 64-bit x86 operating system in pure NASM assembly
;
;  This builds a complete UEFI application (PE32+ image, header written by
;  hand below), so no linker or C toolchain is needed:
;
;      nasm -f bin asmos-uefi.asm -o BOOTX64.EFI
;
;  To boot it, copy BOOTX64.EFI to  \EFI\BOOT\BOOTX64.EFI  on a FAT32 USB
;  stick, disable Secure Boot, and pick the stick in the firmware boot menu.
;
;  Drivers:
;    * Display:  UEFI Graphics Output Protocol (GOP) linear framebuffer.
;                Picks a mode, handles RGB/BGR pixel order, and draws into a
;                RAM back buffer that is copied to video memory, so scrolling
;                never reads slow VRAM.
;    * Keyboard: UEFI Simple Text Input (works with USB keyboards)
;    * Clock, memory map, reboot, shutdown: UEFI boot/runtime services
; =============================================================================

bits 64
default rel
org 0

MAX_W       equ 1920            ; largest mode we will choose ourselves
MAX_H       equ 1200

; ---- UEFI table offsets (x86-64) ----
ST_FW_VENDOR    equ 24
ST_FW_REVISION  equ 32
ST_CONIN        equ 48
ST_CONOUT       equ 64
ST_RT           equ 88
ST_BS           equ 96
BS_GET_MEMMAP   equ 56
BS_ALLOC_POOL   equ 64
BS_FREE_POOL    equ 72
BS_WAIT_EVENT   equ 96
BS_WATCHDOG     equ 256
BS_LOCATE_PROT  equ 320
RT_GET_TIME     equ 24
RT_RESET        equ 104
CONIN_READKEY   equ 8
CONIN_WAITKEY   equ 16
CONOUT_STRING   equ 8
CONOUT_CLEAR    equ 48

; Call a UEFI function (Microsoft x64 ABI): args in RCX, RDX, R8, R9.
; Aligns the stack and provides the 32-byte shadow space.
%macro EFI 1
    push rbp
    mov rbp, rsp
    and rsp, -16
    sub rsp, 48
    call %1
    mov rsp, rbp
    pop rbp
%endmacro

; Same, with a fifth (stack) argument in register %2
%macro EFI5 2
    push rbp
    mov rbp, rsp
    and rsp, -16
    sub rsp, 48
    mov [rsp + 32], %2
    call %1
    mov rsp, rbp
    pop rbp
%endmacro

%macro SAVE 0
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push rbp
    push r8
    push r9
    push r10
    push r11
    push r12
    push r13
    push r14
    push r15
%endmacro

%macro RESTORE 0
    pop r15
    pop r14
    pop r13
    pop r12
    pop r11
    pop r10
    pop r9
    pop r8
    pop rbp
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
%endmacro

; =============================================================================
;  PE32+ header (file alignment = section alignment = 4 KB, so every label's
;  file offset is also its RVA)
; =============================================================================
img_base:
    db 'MZ'
    times 0x3C - ($ - $$) db 0
    dd pe_header

pe_header:
    db 'PE', 0, 0
    dw 0x8664                   ; machine: x86-64
    dw 3                        ; number of sections
    dd 0                        ; timestamp
    dd 0, 0                     ; symbol table, symbol count
    dw opt_header_end - opt_header
    dw 0x0222                   ; executable, large-address aware, no debug

opt_header:
    dw 0x020B                   ; PE32+
    db 0, 0
    dd text_end - text_start    ; size of code
    dd image_end - data_start   ; size of initialised data
    dd 0
    dd entry                    ; entry point
    dd text_start               ; base of code
    dq 0x10000000               ; preferred image base (relocatable anyway)
    dd 0x1000                   ; section alignment
    dd 0x1000                   ; file alignment
    dw 0, 0, 0, 0, 0, 0
    dd 0
    dd image_end                ; size of image
    dd text_start               ; size of headers
    dd 0                        ; checksum
    dw 10                       ; subsystem: EFI application
    dw 0
    dq 0x100000, 0x1000, 0x100000, 0x1000
    dd 0
    dd 16                       ; number of data directories
    dq 0, 0, 0, 0, 0            ; export, import, resource, exception, security
    dd reloc_start, reloc_end - reloc_start   ; base relocations
    times 10 dq 0
opt_header_end:

    db '.text', 0, 0, 0
    dd text_end - text_start, text_start, text_end - text_start, text_start
    dd 0, 0
    dw 0, 0
    dd 0x60000020               ; code, execute, read
    db '.data', 0, 0, 0
    dd data_end - data_start, data_start, data_end - data_start, data_start
    dd 0, 0
    dw 0, 0
    dd 0xC0000040               ; initialised data, read, write
    db '.reloc', 0, 0
    dd reloc_end - reloc_start, reloc_start, image_end - reloc_start, reloc_start
    dd 0, 0
    dw 0, 0
    dd 0x42000040               ; initialised data, discardable, read

    times 0x1000 - ($ - $$) db 0

; =============================================================================
;  Code
; =============================================================================
text_start:

entry:
    push rbx
    push rbp
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    mov [saved_rsp], rsp
    cld
    mov [image_handle], rcx
    mov [systab], rdx
    mov rax, [rdx + ST_BS]
    mov [bs], rax
    mov rax, [rdx + ST_RT]
    mov [rt], rax
    mov rax, [rdx + ST_CONIN]
    mov [conin], rax
    mov rax, [rdx + ST_CONOUT]
    mov [conout], rax

    xor ecx, ecx                ; disable the firmware's 5-minute watchdog
    xor edx, edx
    xor r8d, r8d
    xor r9d, r9d
    mov rax, [bs]
    EFI [rax + BS_WATCHDOG]

    lea rcx, [gop_guid]         ; find the Graphics Output Protocol
    xor edx, edx
    lea r8, [gop]
    mov rax, [bs]
    EFI [rax + BS_LOCATE_PROT]
    test rax, rax
    jnz .no_gop

    call gop_select_mode
    call gfx_init
    jc .bad_format
    call mem_init
    call draw_desktop
    call con_clear
    call print_banner
    jmp shell

.no_gop:
    lea rdx, [w_no_gop]
    jmp fatal
.bad_format:
    lea rdx, [w_bad_format]
fatal:                          ; RDX = UTF-16 message
    mov rcx, [conout]
    EFI [rcx + CONOUT_STRING]
    call kbd_getchar
efi_exit:                       ; return to the firmware
    mov rcx, [conout]
    EFI [rcx + CONOUT_CLEAR]
    mov rsp, [saved_rsp]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbp
    pop rbx
    xor eax, eax
    ret

; -----------------------------------------------------------------------------
;  Display driver (UEFI GOP framebuffer)
; -----------------------------------------------------------------------------

; Keep the firmware's current mode (normally the panel's native resolution)
; unless it is huge or has an unusable pixel format; then choose the largest
; mode up to MAX_W x MAX_H.
gop_select_mode:
    SAVE
    mov rbx, [gop]
    mov rax, [rbx + 24]         ; GOP->Mode
    mov rdx, [rax + 8]          ; Mode->Info
    cmp dword [rdx + 4], MAX_W
    ja .search
    cmp dword [rdx + 8], MAX_H
    ja .search
    cmp dword [rdx + 12], 1     ; pixel format must be RGBX or BGRX
    ja .search
    jmp .done
.search:
    mov r13d, [rax]             ; MaxMode
    mov r14d, -1                ; best mode
    xor r15d, r15d              ; best area
    xor r12d, r12d
.loop:
    cmp r12d, r13d
    jae .chosen
    mov rcx, rbx
    mov edx, r12d
    lea r8, [qm_size]
    lea r9, [qm_info]
    EFI [rbx]                   ; QueryMode
    test rax, rax
    jnz .next
    mov rdx, [qm_info]
    cmp dword [rdx + 12], 1
    ja .next
    mov eax, [rdx + 4]
    cmp eax, MAX_W
    ja .next
    mov ecx, [rdx + 8]
    cmp ecx, MAX_H
    ja .next
    imul eax, ecx
    cmp eax, r15d
    jbe .next
    mov r15d, eax
    mov r14d, r12d
.next:
    inc r12d
    jmp .loop
.chosen:
    cmp r14d, -1
    je .done
    mov rcx, rbx
    mov edx, r14d
    EFI [rbx + 8]               ; SetMode
.done:
    RESTORE
    ret

; Read the active mode, allocate the back buffer. CF=1 if unsupported.
gfx_init:
    SAVE
    mov rax, [gop]
    mov rax, [rax + 24]
    mov ecx, [rax]
    mov [gop_max], ecx
    mov ecx, [rax + 4]
    mov [gop_mode], ecx
    mov rcx, [rax + 24]
    mov [fb_addr], rcx
    mov [back], rcx
    mov rdx, [rax + 8]
    mov ecx, [rdx + 4]
    mov [fb_w], rcx
    mov ecx, [rdx + 8]
    mov [fb_h], rcx
    mov ecx, [rdx + 12]
    mov [pix_fmt], ecx
    cmp ecx, 1
    ja .bad
    mov ecx, [rdx + 32]         ; pixels per scan line
    shl ecx, 2
    mov [fb_pitch], rcx

    mov ecx, 2                  ; AllocatePool(EfiLoaderData, size, &ptr)
    mov rdx, [fb_h]
    imul rdx, [fb_pitch]
    lea r8, [tmp_ptr]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_POOL]
    test rax, rax
    jnz .no_back
    mov rax, [tmp_ptr]
    mov [back], rax
    mov byte [have_back], 1
.no_back:
    lea rdi, [status_str]       ; "1280x800 UEFI GOP"
    mov eax, [fb_w]
    call itoa_dec
    mov al, 'x'
    stosb
    mov eax, [fb_h]
    call itoa_dec
    lea rsi, [s_gop_tag]
.cp:
    lodsb
    stosb
    test al, al
    jnz .cp
    RESTORE
    clc
    ret
.bad:
    RESTORE
    stc
    ret

; EAX = 0xRRGGBB -> native pixel
conv:
    and eax, 0x00FFFFFF
    cmp dword [pix_fmt], 1      ; BGRX: already in the right order
    je .ret
    bswap eax                   ; RGBX: swap red and blue
    shr eax, 8
.ret:
    ret

; EAX = x, EBX = y -> RDI = address in the back buffer
pixel_addr:
    push rdx
    mov edi, ebx
    imul edi, [fb_pitch]
    lea edx, [eax * 4]
    add edi, edx
    add rdi, [back]
    pop rdx
    ret

; Copy a rectangle from the back buffer to video memory.
; EAX = x, EBX = y, ECX = w, EDX = h (already clipped)
flush_rect:
    cmp byte [have_back], 0
    je .ret
    SAVE
    mov r8d, ecx
    call pixel_addr
    mov rsi, rdi
    sub rdi, [back]
    add rdi, [fb_addr]
.row:
    push rsi
    push rdi
    mov ecx, r8d
    rep movsd
    pop rdi
    pop rsi
    add rsi, [fb_pitch]
    add rdi, [fb_pitch]
    dec edx
    jnz .row
    RESTORE
.ret:
    ret

; EAX = x, EBX = y, ECX = w, EDX = h, ESI = 0xRRGGBB (clipped to screen)
fill_rect:
    SAVE
    cmp eax, [fb_w]
    jae .done
    cmp ebx, [fb_h]
    jae .done
    mov ebp, eax
    add ebp, ecx
    cmp ebp, [fb_w]
    jbe .w_ok
    mov ecx, [fb_w]
    sub ecx, eax
.w_ok:
    mov ebp, ebx
    add ebp, edx
    cmp ebp, [fb_h]
    jbe .h_ok
    mov edx, [fb_h]
    sub edx, ebx
.h_ok:
    test ecx, ecx
    jz .done
    test edx, edx
    jz .done
    mov r10d, eax
    mov r11d, edx
    call pixel_addr
    mov eax, esi
    call conv
.row:
    push rdi
    push rcx
    rep stosd
    pop rcx
    pop rdi
    add rdi, [fb_pitch]
    dec edx
    jnz .row
    mov eax, r10d
    mov edx, r11d
    call flush_rect
.done:
    RESTORE
    ret

; EAX = x, EBX = y, CL = character, ESI = fg, EBP = bg (-1 = transparent)
draw_char:
    SAVE
    mov edx, eax
    add edx, 8
    cmp edx, [fb_w]
    ja .done
    mov edx, ebx
    add edx, 16
    cmp edx, [fb_h]
    ja .done
    movzx ecx, cl
    sub ecx, 32
    cmp ecx, 95
    jb .glyph_ok
    mov ecx, '?' - 32
.glyph_ok:
    shl ecx, 4
    lea r8, [font]
    add r8, rcx
    mov r10d, eax
    mov r12d, ebx
    mov eax, esi
    call conv
    mov r9d, eax
    mov eax, ebp
    cmp eax, -1
    je .bg_set
    call conv
.bg_set:
    mov r11d, eax
    mov eax, r10d
    call pixel_addr
    mov edx, 16
.row:
    push rdi
    mov bl, [r8]
    inc r8
    mov ecx, 8
.bit:
    shl bl, 1
    jnc .bg
    mov [rdi], r9d
    jmp .next
.bg:
    cmp r11d, -1
    je .next
    mov [rdi], r11d
.next:
    add rdi, 4
    dec ecx
    jnz .bit
    pop rdi
    add rdi, [fb_pitch]
    dec edx
    jnz .row
    mov eax, r10d
    mov ebx, r12d
    mov ecx, 8
    mov edx, 16
    call flush_rect
.done:
    RESTORE
    ret

; EAX = x, EBX = y, RDX = string, ESI = fg, EBP = bg
draw_string:
    SAVE
.l:
    mov cl, [rdx]
    test cl, cl
    jz .done
    call draw_char
    add eax, 8
    inc rdx
    jmp .l
.done:
    RESTORE
    ret

; -----------------------------------------------------------------------------
;  Desktop
; -----------------------------------------------------------------------------
draw_desktop:
    SAVE
    xor ebx, ebx                ; vertical gradient 0x0F2027 -> 0x2C5364
.bg_row:
    mov eax, 0x2C - 0x0F
    imul eax, ebx
    xor edx, edx
    div dword [fb_h]
    add eax, 0x0F
    shl eax, 16
    mov esi, eax
    mov eax, 0x53 - 0x20
    imul eax, ebx
    xor edx, edx
    div dword [fb_h]
    add eax, 0x20
    shl eax, 8
    or esi, eax
    mov eax, 0x64 - 0x27
    imul eax, ebx
    xor edx, edx
    div dword [fb_h]
    add eax, 0x27
    or esi, eax
    xor eax, eax
    mov ecx, [fb_w]
    mov edx, 1
    call fill_rect
    inc ebx
    cmp ebx, [fb_h]
    jb .bg_row

    xor eax, eax                ; top bar
    xor ebx, ebx
    mov ecx, [fb_w]
    mov edx, 22
    mov esi, 0x161A1E
    call fill_rect
    mov eax, 8
    mov ebx, 3
    lea rdx, [s_brand]
    mov esi, 0x7FDBFF
    mov ebp, -1
    call draw_string
    lea rdx, [status_str]
    xor ecx, ecx
.len:
    cmp byte [rdx + rcx], 0
    je .len_done
    inc ecx
    jmp .len
.len_done:
    shl ecx, 3
    mov eax, [fb_w]
    sub eax, ecx
    sub eax, 8
    mov ebx, 3
    mov esi, 0xB0B8C0
    call draw_string

    mov eax, [fb_w]             ; window geometry: margin = width / 32
    shr eax, 5
    mov [win_x], eax
    mov ecx, [fb_w]
    sub ecx, eax
    sub ecx, eax
    mov [win_w], ecx
    lea ebx, [eax + 22]
    mov [win_y], ebx
    mov edx, [fb_h]
    sub edx, ebx
    sub edx, eax
    mov [win_h], edx

    mov eax, [win_x]            ; shadow, border, body, title bar
    add eax, 5
    mov ebx, [win_y]
    add ebx, 5
    mov ecx, [win_w]
    mov edx, [win_h]
    mov esi, 0x05080A
    call fill_rect
    mov eax, [win_x]
    mov ebx, [win_y]
    mov esi, 0x5A6B7C
    call fill_rect
    inc eax
    inc ebx
    sub ecx, 2
    sub edx, 2
    mov esi, [con_bg]
    call fill_rect
    mov edx, 20
    mov esi, 0x2D5A8C
    call fill_rect
    add eax, 7
    add ebx, 2
    lea rdx, [s_title]
    mov esi, 0xFFFFFF
    mov ebp, -1
    call draw_string

    mov eax, [win_x]            ; title-bar buttons
    add eax, [win_w]
    sub eax, 18
    mov ebx, [win_y]
    add ebx, 6
    mov ecx, 10
    mov edx, 10
    mov esi, 0xFF5F57
    call fill_rect
    sub eax, 16
    mov esi, 0xFEBC2E
    call fill_rect
    sub eax, 16
    mov esi, 0x28C840
    call fill_rect

    mov eax, [win_x]            ; console area
    add eax, 6
    mov [con_x], eax
    mov eax, [win_y]
    add eax, 26
    mov [con_y], eax
    mov eax, [win_w]
    sub eax, 12
    shr eax, 3
    mov [con_cols], eax
    mov eax, [win_h]
    sub eax, 32
    shr eax, 4
    mov [con_rows], eax
    RESTORE
    ret

; -----------------------------------------------------------------------------
;  Text console
; -----------------------------------------------------------------------------
; CL = character, drawn at the cursor cell
con_draw_cell:
    SAVE
    mov eax, [cur_col]
    shl eax, 3
    add eax, [con_x]
    mov ebx, [cur_row]
    shl ebx, 4
    add ebx, [con_y]
    mov esi, [con_fg]
    mov ebp, [con_bg]
    call draw_char
    RESTORE
    ret

con_clear:
    SAVE
    mov eax, [con_x]
    mov ebx, [con_y]
    mov ecx, [con_cols]
    shl ecx, 3
    mov edx, [con_rows]
    shl edx, 4
    mov esi, [con_bg]
    call fill_rect
    mov dword [cur_col], 0
    mov dword [cur_row], 0
    mov cl, '_'
    call con_draw_cell
    RESTORE
    ret

con_scroll:
    SAVE
    mov eax, [con_x]
    mov ebx, [con_y]
    call pixel_addr             ; RDI = top-left of console in back buffer
    mov rsi, [fb_pitch]
    shl rsi, 4
    add rsi, rdi                ; 16 pixel rows further down
    mov ebx, [con_cols]
    shl ebx, 3                  ; pixels per row
    mov edx, [con_rows]
    dec edx
    shl edx, 4
    jz .clear
.mv:
    push rsi
    push rdi
    mov ecx, ebx
    rep movsd
    pop rdi
    pop rsi
    add rsi, [fb_pitch]
    add rdi, [fb_pitch]
    dec edx
    jnz .mv
    mov eax, [con_x]            ; show the moved lines
    mov ebx, [con_y]
    mov ecx, [con_cols]
    shl ecx, 3
    mov edx, [con_rows]
    dec edx
    shl edx, 4
    call flush_rect
.clear:
    mov eax, [con_x]
    mov ebx, [con_rows]
    dec ebx
    shl ebx, 4
    add ebx, [con_y]
    mov ecx, [con_cols]
    shl ecx, 3
    mov edx, 16
    mov esi, [con_bg]
    call fill_rect
    RESTORE
    ret

; AL = character
con_putc:
    SAVE
    mov dl, al
    mov cl, ' '
    call con_draw_cell
    cmp dl, 10
    je .newline
    cmp dl, 8
    je .backspace
    mov cl, dl
    call con_draw_cell
    inc dword [cur_col]
    mov eax, [cur_col]
    cmp eax, [con_cols]
    jb .done
.newline:
    mov dword [cur_col], 0
    inc dword [cur_row]
    mov eax, [cur_row]
    cmp eax, [con_rows]
    jb .done
    call con_scroll
    mov eax, [con_rows]
    dec eax
    mov [cur_row], eax
    jmp .done
.backspace:
    cmp dword [cur_col], 0
    je .done
    dec dword [cur_col]
.done:
    mov cl, '_'
    call con_draw_cell
    RESTORE
    ret

; RSI = zero-terminated string
con_puts:
    SAVE
.l:
    lodsb
    test al, al
    jz .done
    call con_putc
    jmp .l
.done:
    RESTORE
    ret

; RSI = UTF-16 string (non-ASCII shown as '?')
con_puts_w:
    SAVE
.l:
    lodsw
    test ax, ax
    jz .done
    cmp ax, 127
    jb .ok
    mov al, '?'
.ok:
    call con_putc
    jmp .l
.done:
    RESTORE
    ret

; RSI = string, EAX = colour
con_puts_color:
    push qword [con_fg]
    mov [con_fg], eax
    call con_puts
    pop qword [con_fg]
    ret

; EAX = value, RDI = buffer -> digits written, RDI advanced
itoa_dec:
    push rax
    push rbx
    push rcx
    push rdx
    mov ebx, 10
    xor ecx, ecx
.div:
    xor edx, edx
    div ebx
    push rdx
    inc ecx
    test eax, eax
    jnz .div
.out:
    pop rax
    add al, '0'
    stosb
    loop .out
    mov byte [rdi], 0
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

con_print_dec:
    SAVE
    lea rdi, [num_buf]
    call itoa_dec
    lea rsi, [num_buf]
    call con_puts
    RESTORE
    ret

; RAX = value, ECX = number of hex digits
con_print_hex:
    SAVE
    mov rdx, rax
    mov ebx, 16                 ; rotate so the wanted digits come first
    sub ebx, ecx
    shl ebx, 2
    push rcx
    mov ecx, ebx
    rol rdx, cl
    pop rcx
    mov al, '0'
    call con_putc
    mov al, 'x'
    call con_putc
    lea rbx, [hex_digits]
.l:
    rol rdx, 4
    mov eax, edx
    and eax, 15
    mov al, [rbx + rax]
    call con_putc
    loop .l
    RESTORE
    ret

; EAX = 0..99, printed with two digits
con_print_2d:
    SAVE
    xor edx, edx
    mov ebx, 10
    div ebx
    add al, '0'
    call con_putc
    mov al, dl
    add al, '0'
    call con_putc
    RESTORE
    ret

; -----------------------------------------------------------------------------
;  Keyboard (UEFI Simple Text Input)
; -----------------------------------------------------------------------------
; Returns AL = ASCII (printable, 10 for Enter, 8 for Backspace). Blocks.
kbd_getchar:
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
.read:
    mov rcx, [conin]
    lea rdx, [key]
    EFI [rcx + CONIN_READKEY]
    test rax, rax
    jz .got
    mov ecx, 1                  ; WaitForEvent(1, &ConIn->WaitForKey, &index)
    mov rdx, [conin]
    add rdx, CONIN_WAITKEY
    lea r8, [event_index]
    mov rax, [bs]
    EFI [rax + BS_WAIT_EVENT]
    jmp .read
.got:
    movzx eax, word [key + 2]   ; UnicodeChar
    cmp eax, 13
    jne .not_cr
    mov eax, 10
    jmp .ret
.not_cr:
    cmp eax, 8
    je .ret
    cmp eax, 32
    jb .read
    cmp eax, 126
    ja .read
.ret:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    ret

; -----------------------------------------------------------------------------
;  Memory map: total usable RAM
; -----------------------------------------------------------------------------
mem_init:
    SAVE
    mov qword [mm_size], 0      ; first call just reports the size needed
    lea rcx, [mm_size]
    xor edx, edx
    lea r8, [mm_key]
    lea r9, [mm_dsize]
    lea r10, [mm_dver]
    mov rax, [bs]
    EFI5 [rax + BS_GET_MEMMAP], r10
    add qword [mm_size], 4096
    mov ecx, 2
    mov rdx, [mm_size]
    lea r8, [mm_buf]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_POOL]
    test rax, rax
    jnz .done
    lea rcx, [mm_size]
    mov rdx, [mm_buf]
    lea r8, [mm_key]
    lea r9, [mm_dsize]
    lea r10, [mm_dver]
    mov rax, [bs]
    EFI5 [rax + BS_GET_MEMMAP], r10
    test rax, rax
    jnz .free
    cmp qword [mm_dsize], 0
    je .free
    mov rsi, [mm_buf]
    mov rdi, rsi
    add rdi, [mm_size]
    xor r12d, r12d              ; pages
.l:
    cmp rsi, rdi
    jae .sum
    mov eax, [rsi]              ; type: loader/boot-services code+data, free
    cmp eax, 7
    je .add
    cmp eax, 1
    jb .n
    cmp eax, 4
    ja .n
.add:
    add r12, [rsi + 24]
.n:
    add rsi, [mm_dsize]
    jmp .l
.sum:
    shl r12, 2
    mov [mem_kb], r12
.free:
    mov rcx, [mm_buf]
    mov rax, [bs]
    EFI [rax + BS_FREE_POOL]
.done:
    RESTORE
    ret

; -----------------------------------------------------------------------------
;  Shell
; -----------------------------------------------------------------------------
LINE_MAX equ 72

print_banner:
    lea rsi, [s_banner1]
    mov eax, 0x7FDBFF
    call con_puts_color
    lea rsi, [s_banner2]
    jmp con_puts

shell:
.prompt:
    lea rsi, [s_prompt]
    mov eax, 0x50FA7B
    call con_puts_color
    xor ecx, ecx
    lea rbx, [line_buf]
.key:
    call kbd_getchar
    cmp al, 10
    je .enter
    cmp al, 8
    je .bs
    cmp ecx, LINE_MAX
    jae .key
    mov [rbx + rcx], al
    inc ecx
    call con_putc
    jmp .key
.bs:
    test ecx, ecx
    jz .key
    dec ecx
    call con_putc
    jmp .key
.enter:
    mov byte [rbx + rcx], 0
    mov al, 10
    call con_putc
    call run_command
    jmp .prompt

run_command:
    lea rsi, [line_buf]
.skip:
    cmp byte [rsi], ' '
    jne .skipped
    inc rsi
    jmp .skip
.skipped:
    cmp byte [rsi], 0
    je .ret
    lea rbx, [cmd_table]
    lea r12, [img_base]
.next:
    mov edi, [rbx]
    test edi, edi
    jz .unknown
    add rdi, r12
    push rsi
.cmp:
    mov al, [rdi]
    test al, al
    jz .name_end
    cmp al, [rsi]
    jne .mismatch
    inc rsi
    inc rdi
    jmp .cmp
.name_end:
    mov al, [rsi]
    test al, al
    jz .match
    cmp al, ' '
    je .match
.mismatch:
    pop rsi
    add rbx, 8
    jmp .next
.match:
    pop rax
.args:
    cmp byte [rsi], ' '
    jne .call
    inc rsi
    jmp .args
.call:
    mov eax, [rbx + 4]
    add rax, r12
    call rax
.ret:
    ret
.unknown:
    push rsi
    lea rsi, [s_unknown]
    mov eax, 0xFF6B6B
    call con_puts_color
    pop rsi
    call con_puts
    mov al, 10
    jmp con_putc

cmd_help:
    lea rsi, [s_help]
    jmp con_puts

cmd_clear:
    jmp con_clear

cmd_echo:
    call con_puts
    mov al, 10
    jmp con_putc

cmd_about:
    lea rsi, [s_about]
    jmp con_puts

cmd_info:
    lea rsi, [s_i_driver]
    call con_puts
    lea rsi, [s_i_mode]
    call con_puts
    mov eax, [gop_mode]
    call con_print_dec
    lea rsi, [s_of]
    call con_puts
    mov eax, [gop_max]
    call con_print_dec
    lea rsi, [s_i_fmt]
    call con_puts
    lea rsi, [s_fmt_rgb]
    cmp dword [pix_fmt], 1
    jne .fmt
    lea rsi, [s_fmt_bgr]
.fmt:
    call con_puts
    lea rsi, [s_i_res]
    call con_puts
    mov eax, [fb_w]
    call con_print_dec
    lea rsi, [s_x]
    call con_puts
    mov eax, [fb_h]
    call con_print_dec
    lea rsi, [s_bpp]
    call con_puts
    lea rsi, [s_i_fb]
    call con_puts
    mov rax, [fb_addr]
    mov ecx, 16
    call con_print_hex
    lea rsi, [s_i_pitch]
    call con_puts
    mov eax, [fb_pitch]
    call con_print_dec
    lea rsi, [s_bytes]
    call con_puts
    lea rsi, [s_i_back]
    call con_puts
    lea rsi, [s_back_yes]
    cmp byte [have_back], 0
    jne .back
    lea rsi, [s_back_no]
.back:
    call con_puts
    lea rsi, [s_i_fw]
    call con_puts
    mov rax, [systab]
    mov rsi, [rax + ST_FW_VENDOR]
    call con_puts_w
    lea rsi, [s_rev]
    call con_puts
    mov rax, [systab]
    mov eax, [rax + ST_FW_REVISION]
    mov ecx, 8
    call con_print_hex
    lea rsi, [s_i_mem]
    call con_puts
    mov rax, [mem_kb]
    shr rax, 10
    call con_print_dec
    lea rsi, [s_mb]
    call con_puts
    lea rsi, [s_i_kernel]
    call con_puts
    mov eax, image_end
    call con_print_dec
    lea rsi, [s_bytes]
    call con_puts
    mov al, 10
    jmp con_putc

cmd_time:
    lea rcx, [efi_time]         ; RT->GetTime(&time, NULL)
    xor edx, edx
    mov rax, [rt]
    EFI [rax + RT_GET_TIME]
    lea rsi, [s_time]
    call con_puts
    movzx eax, word [efi_time]
    call con_print_dec
    mov al, '-'
    call con_putc
    movzx eax, byte [efi_time + 2]
    call con_print_2d
    mov al, '-'
    call con_putc
    movzx eax, byte [efi_time + 3]
    call con_print_2d
    mov al, ' '
    call con_putc
    movzx eax, byte [efi_time + 4]
    call con_print_2d
    mov al, ':'
    call con_putc
    movzx eax, byte [efi_time + 5]
    call con_print_2d
    mov al, ':'
    call con_putc
    movzx eax, byte [efi_time + 6]
    call con_print_2d
    mov al, 10
    jmp con_putc

cmd_reboot:
    xor ecx, ecx                ; EfiResetCold
    jmp reset
cmd_shutdown:
    mov ecx, 2                  ; EfiResetShutdown
reset:
    xor edx, edx
    xor r8d, r8d
    xor r9d, r9d
    mov rax, [rt]
    EFI [rax + RT_RESET]
    ret

cmd_exit:
    jmp efi_exit

wait_and_restore:
    mov eax, 8
    mov ebx, [fb_h]
    sub ebx, 20
    lea rdx, [s_press_key]
    mov esi, 0xFFFFFF
    xor ebp, ebp
    call draw_string
    call kbd_getchar
    call draw_desktop
    jmp con_clear

; Full-screen colour test: R = x, G = y, B = x xor y
cmd_demo:
    SAVE
    xor ebx, ebx
.row:
    xor eax, eax
    call pixel_addr
    xor ecx, ecx
.col:
    mov eax, ecx
    shl eax, 8
    xor edx, edx
    div dword [fb_w]
    mov ebp, eax
    shl ebp, 16
    mov eax, ebx
    shl eax, 8
    xor edx, edx
    div dword [fb_h]
    shl eax, 8
    or ebp, eax
    mov eax, ecx
    xor eax, ebx
    and eax, 0xFF
    or eax, ebp
    call conv
    stosd
    inc ecx
    cmp ecx, [fb_w]
    jb .col
    xor eax, eax
    mov ecx, [fb_w]
    mov edx, 1
    call flush_rect
    inc ebx
    cmp ebx, [fb_h]
    jb .row
    RESTORE
    jmp wait_and_restore

; Full-screen Mandelbrot set, 20.12 fixed point integer maths
MAXIT equ 96
cmd_mandel:
    SAVE
    mov eax, 3 * 4096 + 2048    ; 3.5 units across the screen
    xor edx, edx
    div dword [fb_w]
    mov r15d, eax               ; step
    mov eax, [fb_w]
    shr eax, 1
    imul eax, r15d
    neg eax
    sub eax, 3072               ; centre x = -0.75
    mov [m_cx0], eax
    mov eax, [fb_h]
    shr eax, 1
    imul eax, r15d
    neg eax
    mov [m_cy0], eax
    lea r14, [mandel_pal]
    xor ebx, ebx
.row:
    xor eax, eax
    call pixel_addr
    mov r12d, ebx               ; ci
    imul r12d, r15d
    add r12d, [m_cy0]
    mov r13d, [m_cx0]           ; cr
    xor esi, esi                ; column
.col:
    xor r8d, r8d                ; zr
    xor r9d, r9d                ; zi
    xor ecx, ecx
.iter:
    mov r10d, r8d
    imul r10d, r10d
    sar r10d, 12                ; zr^2
    mov r11d, r9d
    imul r11d, r11d
    sar r11d, 12                ; zi^2
    lea eax, [r10d + r11d]
    cmp eax, 4 * 4096
    jg .escaped
    mov eax, r8d
    imul eax, r9d
    sar eax, 11                 ; 2 * zr * zi
    add eax, r12d
    mov r9d, eax
    mov r8d, r10d
    sub r8d, r11d
    add r8d, r13d
    inc ecx
    cmp ecx, MAXIT
    jb .iter
    xor eax, eax
    jmp .plot
.escaped:
    and ecx, 15
    mov eax, [r14 + rcx * 4]
.plot:
    call conv
    stosd
    add r13d, r15d
    inc esi
    cmp esi, [fb_w]
    jb .col
    xor eax, eax
    mov ecx, [fb_w]
    mov edx, 1
    call flush_rect
    inc ebx
    cmp ebx, [fb_h]
    jb .row
    RESTORE
    jmp wait_and_restore

    align 0x1000, db 0
text_end:

; =============================================================================
;  Data
; =============================================================================
data_start:

image_handle dq 0
systab       dq 0
bs           dq 0
rt           dq 0
conin        dq 0
conout       dq 0
gop          dq 0
saved_rsp    dq 0
tmp_ptr      dq 0
qm_size      dq 0
qm_info      dq 0
key          dd 0
event_index  dq 0
mm_size      dq 0
mm_buf       dq 0
mm_key       dq 0
mm_dsize     dq 0
mm_dver      dq 0
mem_kb       dq 0
efi_time     times 16 db 0

fb_addr   dq 0
back      dq 0
fb_pitch  dq 0
fb_w      dq 0
fb_h      dq 0
pix_fmt   dd 0
gop_mode  dd 0
gop_max   dd 0
have_back db 0

win_x    dd 0
win_y    dd 0
win_w    dd 0
win_h    dd 0
con_x    dd 0
con_y    dd 0
con_cols dd 0
con_rows dd 0
cur_col  dd 0
cur_row  dd 0
con_fg   dq 0xD8DEE9
con_bg   dd 0x101418

m_cx0    dd 0
m_cy0    dd 0

gop_guid:
    dd 0x9042A9DE
    dw 0x23DC, 0x4A38
    db 0x96, 0xFB, 0x7A, 0xDE, 0xD0, 0x80, 0x51, 0x6A

cmd_table:                      ; RVAs of name and handler
    dd s_c_help,     cmd_help
    dd s_c_clear,    cmd_clear
    dd s_c_cls,      cmd_clear
    dd s_c_info,     cmd_info
    dd s_c_time,     cmd_time
    dd s_c_echo,     cmd_echo
    dd s_c_mandel,   cmd_mandel
    dd s_c_demo,     cmd_demo
    dd s_c_about,    cmd_about
    dd s_c_reboot,   cmd_reboot
    dd s_c_shutdown, cmd_shutdown
    dd s_c_halt,     cmd_shutdown
    dd s_c_exit,     cmd_exit
    dd 0

mandel_pal:
    dd 0x421E0F, 0x19071A, 0x09012F, 0x040449, 0x000764, 0x0C2C8A, 0x1852B1, 0x397DD1
    dd 0x86B5E5, 0xD3ECF8, 0xF1E9BF, 0xF8C95F, 0xFFAA00, 0xCC8000, 0x995700, 0x6A3403

hex_digits db '0123456789ABCDEF'

w_no_gop     dw __utf16__(`AsmOS: no graphics output (GOP) found.\r\nPress a key to return to the firmware.\r\n`), 0
w_bad_format dw __utf16__(`AsmOS: unsupported framebuffer pixel format.\r\nPress a key to return to the firmware.\r\n`), 0

s_brand    db 'AsmOS', 0
s_title    db 'Terminal', 0
s_gop_tag  db ' UEFI GOP', 0
s_prompt   db 'asmos> ', 0
s_unknown  db 'Unknown command: ', 0
s_banner1  db 'AsmOS 1.0 for UEFI - 64-bit long mode, 100% x86 assembly', 10, 0
s_banner2  db 'Type "help" for a list of commands.', 10, 10, 0
s_help     db 'Commands:', 10
           db '  help      this list', 10
           db '  info      display driver, video mode, firmware and memory', 10
           db '  mandel    draw the Mandelbrot set (full screen)', 10
           db '  demo      full-screen colour test pattern', 10
           db '  time      read the real-time clock', 10
           db '  echo X    print X', 10
           db '  clear     clear the terminal', 10
           db '  about     about AsmOS', 10
           db '  reboot    restart the machine', 10
           db '  shutdown  power off', 10
           db '  exit      return to the UEFI firmware', 10, 0
s_about    db 'AsmOS for UEFI: a PE32+ UEFI application written entirely in', 10
           db 'NASM, header included. Display driver on the UEFI Graphics', 10
           db 'Output Protocol framebuffer with a RAM back buffer.', 10
           db 'No C, no libraries, no linker.', 10, 0
s_i_driver db 'Display driver : UEFI GOP linear framebuffer', 10, 0
s_i_mode   db 'GOP mode       : ', 0
s_of       db ' of ', 0
s_i_fmt    db ', pixel format ', 0
s_fmt_rgb  db 'RGBX', 0
s_fmt_bgr  db 'BGRX', 0
s_i_res    db 10, 'Resolution     : ', 0
s_x        db ' x ', 0
s_bpp      db ', 32 bits per pixel', 0
s_i_fb     db 10, 'Framebuffer    : ', 0
s_i_pitch  db ', pitch ', 0
s_bytes    db ' bytes', 0
s_i_back   db 10, 'Back buffer    : ', 0
s_back_yes db 'yes (RAM, copied to video memory)', 0
s_back_no  db 'no (drawing straight to video memory)', 0
s_i_fw     db 10, 'Firmware       : ', 0
s_rev      db ', revision ', 0
s_i_mem    db 10, 'Usable memory  : ', 0
s_mb       db ' MB', 0
s_i_kernel db 10, 'OS image size  : ', 0
s_time     db 'Time: ', 0
s_press_key db ' Press any key to return ', 0

s_c_help     db 'help', 0
s_c_clear    db 'clear', 0
s_c_cls      db 'cls', 0
s_c_info     db 'info', 0
s_c_time     db 'time', 0
s_c_echo     db 'echo', 0
s_c_mandel   db 'mandel', 0
s_c_demo     db 'demo', 0
s_c_about    db 'about', 0
s_c_reboot   db 'reboot', 0
s_c_shutdown db 'shutdown', 0
s_c_halt     db 'halt', 0
s_c_exit     db 'exit', 0

status_str times 32 db 0
num_buf    times 24 db 0
line_buf   times LINE_MAX + 1 db 0

font:
; 8x16 bitmap font, ASCII 32-126, rendered from DejaVu Sans Mono
; (Bitstream Vera / DejaVu licence: free to use and embed)
    db 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00  ;  
    db 0x00,0x00,0x18,0x18,0x18,0x08,0x08,0x08,0x00,0x00,0x18,0x18,0x00,0x00,0x00,0x00  ; !
    db 0x00,0x00,0x34,0x34,0x34,0x34,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00  ; "
    db 0x00,0x00,0x1A,0x12,0x12,0x7F,0x34,0x24,0xFF,0x2C,0x68,0x48,0x00,0x00,0x00,0x00  ; #
    db 0x00,0x08,0x08,0x3C,0x2A,0x68,0x28,0x1C,0x0A,0x0B,0x4A,0x3C,0x08,0x08,0x00,0x00  ; $
    db 0x00,0x00,0x70,0x90,0x98,0x73,0x0C,0x10,0x46,0x09,0x09,0x06,0x00,0x00,0x00,0x00  ; %
    db 0x00,0x00,0x3C,0x20,0x20,0x20,0x70,0x59,0xCD,0xC7,0x66,0x3F,0x00,0x00,0x00,0x00  ; &
    db 0x00,0x00,0x08,0x08,0x08,0x08,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00  ; '
    db 0x00,0x04,0x08,0x08,0x18,0x10,0x10,0x10,0x10,0x18,0x08,0x08,0x04,0x00,0x00,0x00  ; (
    db 0x00,0x10,0x10,0x08,0x08,0x08,0x0C,0x0C,0x08,0x08,0x08,0x10,0x10,0x00,0x00,0x00  ; )
    db 0x00,0x00,0x08,0x4A,0x1C,0x1C,0x4A,0x08,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00  ; *
    db 0x00,0x00,0x00,0x00,0x08,0x08,0x08,0x7F,0x08,0x08,0x08,0x00,0x00,0x00,0x00,0x00  ; +
    db 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x18,0x18,0x18,0x10,0x00,0x00  ; ,
    db 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x3C,0x00,0x00,0x00,0x00,0x00,0x00,0x00  ; -
    db 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x18,0x18,0x00,0x00,0x00,0x00  ; .
    db 0x00,0x00,0x02,0x06,0x04,0x0C,0x08,0x08,0x10,0x10,0x30,0x20,0x60,0x40,0x00,0x00  ; /
    db 0x00,0x00,0x3C,0x26,0x62,0x42,0x43,0x4B,0x42,0x62,0x26,0x3C,0x00,0x00,0x00,0x00  ; 0
    db 0x00,0x00,0x18,0x28,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x3F,0x00,0x00,0x00,0x00  ; 1
    db 0x00,0x00,0x3C,0x46,0x02,0x02,0x06,0x0C,0x18,0x30,0x60,0x7E,0x00,0x00,0x00,0x00  ; 2
    db 0x00,0x00,0x3C,0x46,0x02,0x06,0x1C,0x06,0x02,0x02,0x46,0x3C,0x00,0x00,0x00,0x00  ; 3
    db 0x00,0x00,0x0C,0x0C,0x14,0x24,0x24,0x44,0x7F,0x04,0x04,0x04,0x00,0x00,0x00,0x00  ; 4
    db 0x00,0x00,0x7E,0x60,0x60,0x7C,0x06,0x02,0x02,0x02,0x46,0x3C,0x00,0x00,0x00,0x00  ; 5
    db 0x00,0x00,0x1C,0x22,0x60,0x40,0x5C,0x62,0x62,0x62,0x22,0x3C,0x00,0x00,0x00,0x00  ; 6
    db 0x00,0x00,0x7E,0x02,0x06,0x04,0x0C,0x08,0x08,0x18,0x10,0x30,0x00,0x00,0x00,0x00  ; 7
    db 0x00,0x00,0x3C,0x66,0x62,0x26,0x3C,0x66,0x42,0x42,0x66,0x3C,0x00,0x00,0x00,0x00  ; 8
    db 0x00,0x00,0x3C,0x66,0x42,0x42,0x66,0x3E,0x02,0x02,0x06,0x3C,0x00,0x00,0x00,0x00  ; 9
    db 0x00,0x00,0x00,0x00,0x00,0x18,0x18,0x00,0x00,0x00,0x18,0x18,0x00,0x00,0x00,0x00  ; :
    db 0x00,0x00,0x00,0x00,0x00,0x18,0x18,0x00,0x00,0x00,0x18,0x18,0x18,0x10,0x00,0x00  ; semicolon
    db 0x00,0x00,0x00,0x00,0x01,0x0E,0x38,0x60,0x38,0x0E,0x01,0x00,0x00,0x00,0x00,0x00  ; <
    db 0x00,0x00,0x00,0x00,0x00,0x7F,0x00,0x00,0x7F,0x00,0x00,0x00,0x00,0x00,0x00,0x00  ; =
    db 0x00,0x00,0x00,0x00,0x40,0x70,0x0E,0x03,0x0E,0x70,0x40,0x00,0x00,0x00,0x00,0x00  ; >
    db 0x00,0x00,0x3C,0x26,0x02,0x06,0x0C,0x18,0x18,0x00,0x18,0x18,0x00,0x00,0x00,0x00  ; ?
    db 0x00,0x00,0x1E,0x23,0x41,0x4F,0x93,0x91,0x91,0x93,0x4F,0x40,0x20,0x1E,0x00,0x00  ; @
    db 0x00,0x00,0x18,0x1C,0x14,0x34,0x24,0x26,0x7E,0x42,0x43,0xC1,0x00,0x00,0x00,0x00  ; A
    db 0x00,0x00,0x7C,0x62,0x62,0x62,0x7C,0x62,0x63,0x63,0x62,0x7C,0x00,0x00,0x00,0x00  ; B
    db 0x00,0x00,0x1E,0x30,0x60,0x60,0x40,0x40,0x60,0x60,0x30,0x1E,0x00,0x00,0x00,0x00  ; C
    db 0x00,0x00,0x78,0x46,0x42,0x42,0x43,0x43,0x42,0x42,0x46,0x78,0x00,0x00,0x00,0x00  ; D
    db 0x00,0x00,0x7E,0x60,0x60,0x60,0x7E,0x60,0x60,0x60,0x60,0x7F,0x00,0x00,0x00,0x00  ; E
    db 0x00,0x00,0x3F,0x20,0x20,0x20,0x3E,0x20,0x20,0x20,0x20,0x20,0x00,0x00,0x00,0x00  ; F
    db 0x00,0x00,0x1C,0x22,0x60,0x40,0x40,0x47,0x43,0x63,0x23,0x1E,0x00,0x00,0x00,0x00  ; G
    db 0x00,0x00,0x43,0x43,0x43,0x43,0x7F,0x43,0x43,0x43,0x43,0x43,0x00,0x00,0x00,0x00  ; H
    db 0x00,0x00,0x7E,0x18,0x18,0x18,0x18,0x18,0x18,0x18,0x18,0x7E,0x00,0x00,0x00,0x00  ; I
    db 0x00,0x00,0x1E,0x06,0x06,0x06,0x06,0x06,0x06,0x04,0x44,0x38,0x00,0x00,0x00,0x00  ; J
    db 0x00,0x00,0x43,0x46,0x4C,0x58,0x78,0x68,0x4C,0x46,0x42,0x43,0x00,0x00,0x00,0x00  ; K
    db 0x00,0x00,0x60,0x60,0x60,0x60,0x60,0x60,0x60,0x60,0x60,0x7F,0x00,0x00,0x00,0x00  ; L
    db 0x00,0x00,0x63,0x67,0x67,0x55,0x59,0x59,0x41,0x41,0x41,0x41,0x00,0x00,0x00,0x00  ; M
    db 0x00,0x00,0x63,0x63,0x73,0x53,0x5B,0x4B,0x4B,0x47,0x47,0x47,0x00,0x00,0x00,0x00  ; N
    db 0x00,0x00,0x3C,0x66,0x62,0x43,0x43,0x43,0x43,0x62,0x66,0x3C,0x00,0x00,0x00,0x00  ; O
    db 0x00,0x00,0x7C,0x62,0x63,0x63,0x62,0x7C,0x60,0x60,0x60,0x60,0x00,0x00,0x00,0x00  ; P
    db 0x00,0x00,0x3C,0x66,0x62,0x43,0x43,0x43,0x43,0x62,0x66,0x3C,0x06,0x02,0x00,0x00  ; Q
    db 0x00,0x00,0x7C,0x46,0x42,0x42,0x46,0x7C,0x46,0x42,0x43,0x41,0x00,0x00,0x00,0x00  ; R
    db 0x00,0x00,0x3C,0x62,0x40,0x60,0x38,0x0E,0x02,0x02,0x42,0x3C,0x00,0x00,0x00,0x00  ; S
    db 0x00,0x00,0xFF,0x18,0x18,0x18,0x18,0x18,0x18,0x18,0x18,0x18,0x00,0x00,0x00,0x00  ; T
    db 0x00,0x00,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x42,0x66,0x3C,0x00,0x00,0x00,0x00  ; U
    db 0x00,0x00,0x43,0x43,0x62,0x62,0x26,0x24,0x34,0x14,0x1C,0x18,0x00,0x00,0x00,0x00  ; V
    db 0x00,0x00,0x81,0xC1,0xC1,0x59,0x59,0x5F,0x56,0x66,0x66,0x66,0x00,0x00,0x00,0x00  ; W
    db 0x00,0x00,0x43,0x22,0x34,0x1C,0x18,0x1C,0x34,0x26,0x62,0xC3,0x00,0x00,0x00,0x00  ; X
    db 0x00,0x00,0x43,0x62,0x26,0x34,0x1C,0x18,0x18,0x18,0x18,0x18,0x00,0x00,0x00,0x00  ; Y
    db 0x00,0x00,0x7F,0x03,0x06,0x04,0x0C,0x18,0x10,0x30,0x60,0x7F,0x00,0x00,0x00,0x00  ; Z
    db 0x00,0x1C,0x10,0x10,0x10,0x10,0x10,0x10,0x10,0x10,0x10,0x10,0x1C,0x00,0x00,0x00  ; [
    db 0x00,0x00,0x40,0x60,0x20,0x30,0x10,0x10,0x08,0x08,0x0C,0x04,0x06,0x02,0x00,0x00  ; backslash
    db 0x00,0x38,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x38,0x00,0x00,0x00  ; ]
    db 0x00,0x00,0x18,0x3C,0x26,0x43,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00  ; ^
    db 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0xFF,0x00  ; _
    db 0x30,0x10,0x08,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00  ; `
    db 0x00,0x00,0x00,0x00,0x3C,0x06,0x02,0x3E,0x62,0x42,0x66,0x3A,0x00,0x00,0x00,0x00  ; a
    db 0x00,0x60,0x60,0x60,0x7C,0x66,0x62,0x63,0x63,0x62,0x66,0x7C,0x00,0x00,0x00,0x00  ; b
    db 0x00,0x00,0x00,0x00,0x1E,0x30,0x20,0x60,0x60,0x20,0x30,0x1E,0x00,0x00,0x00,0x00  ; c
    db 0x00,0x02,0x02,0x02,0x3A,0x66,0x42,0x42,0x42,0x42,0x66,0x3A,0x00,0x00,0x00,0x00  ; d
    db 0x00,0x00,0x00,0x00,0x1C,0x22,0x43,0x7F,0x40,0x40,0x22,0x1C,0x00,0x00,0x00,0x00  ; e
    db 0x00,0x0E,0x18,0x18,0x7E,0x18,0x18,0x18,0x18,0x18,0x18,0x18,0x00,0x00,0x00,0x00  ; f
    db 0x00,0x00,0x00,0x00,0x3A,0x66,0x42,0x42,0x42,0x42,0x66,0x3A,0x02,0x26,0x3C,0x00  ; g
    db 0x00,0x60,0x60,0x60,0x7C,0x66,0x62,0x62,0x62,0x62,0x62,0x62,0x00,0x00,0x00,0x00  ; h
    db 0x00,0x08,0x08,0x00,0x38,0x08,0x08,0x08,0x08,0x08,0x08,0x7F,0x00,0x00,0x00,0x00  ; i
    db 0x00,0x08,0x08,0x00,0x38,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x70,0x00  ; j
    db 0x00,0x20,0x20,0x20,0x22,0x24,0x28,0x38,0x2C,0x26,0x22,0x23,0x00,0x00,0x00,0x00  ; k
    db 0x00,0x70,0x10,0x10,0x10,0x10,0x10,0x10,0x10,0x10,0x18,0x0E,0x00,0x00,0x00,0x00  ; l
    db 0x00,0x00,0x00,0x00,0x76,0x5B,0x49,0x49,0x49,0x49,0x49,0x49,0x00,0x00,0x00,0x00  ; m
    db 0x00,0x00,0x00,0x00,0x7C,0x66,0x62,0x62,0x62,0x62,0x62,0x62,0x00,0x00,0x00,0x00  ; n
    db 0x00,0x00,0x00,0x00,0x3C,0x26,0x62,0x42,0x42,0x62,0x26,0x3C,0x00,0x00,0x00,0x00  ; o
    db 0x00,0x00,0x00,0x00,0x7C,0x66,0x62,0x63,0x63,0x62,0x66,0x7C,0x60,0x60,0x60,0x00  ; p
    db 0x00,0x00,0x00,0x00,0x3A,0x26,0x42,0x42,0x42,0x42,0x66,0x3A,0x02,0x02,0x02,0x00  ; q
    db 0x00,0x00,0x00,0x00,0x3F,0x38,0x30,0x30,0x30,0x30,0x30,0x30,0x00,0x00,0x00,0x00  ; r
    db 0x00,0x00,0x00,0x00,0x3C,0x22,0x20,0x38,0x0E,0x02,0x06,0x3C,0x00,0x00,0x00,0x00  ; s
    db 0x00,0x00,0x10,0x10,0x7E,0x10,0x10,0x10,0x10,0x10,0x18,0x0E,0x00,0x00,0x00,0x00  ; t
    db 0x00,0x00,0x00,0x00,0x62,0x62,0x62,0x62,0x62,0x62,0x26,0x3A,0x00,0x00,0x00,0x00  ; u
    db 0x00,0x00,0x00,0x00,0x43,0x62,0x22,0x26,0x34,0x14,0x1C,0x18,0x00,0x00,0x00,0x00  ; v
    db 0x00,0x00,0x00,0x00,0x81,0xC1,0x49,0x5B,0x5A,0x76,0x66,0x26,0x00,0x00,0x00,0x00  ; w
    db 0x00,0x00,0x00,0x00,0x62,0x26,0x1C,0x18,0x18,0x34,0x26,0x43,0x00,0x00,0x00,0x00  ; x
    db 0x00,0x00,0x00,0x00,0x43,0x62,0x22,0x26,0x34,0x1C,0x1C,0x18,0x18,0x10,0x70,0x00  ; y
    db 0x00,0x00,0x00,0x00,0x3E,0x06,0x04,0x08,0x18,0x30,0x20,0x7E,0x00,0x00,0x00,0x00  ; z
    db 0x00,0x0E,0x08,0x08,0x08,0x08,0x18,0x70,0x18,0x08,0x08,0x08,0x08,0x0E,0x00,0x00  ; {
    db 0x00,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x08,0x00  ; |
    db 0x00,0x70,0x18,0x18,0x18,0x08,0x08,0x0E,0x08,0x08,0x18,0x18,0x18,0x70,0x00,0x00  ; }
    db 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x71,0x0E,0x00,0x00,0x00,0x00,0x00,0x00,0x00  ; ~

    align 0x1000, db 0
data_end:

; A single no-op base-relocation block: the image is position independent,
; but some firmware refuses images without a relocation directory.
reloc_start:
    dd text_start               ; page RVA
    dd reloc_end - reloc_start  ; block size
    dw 0, 0                     ; IMAGE_REL_BASED_ABSOLUTE (padding) entries
reloc_end:
    align 0x1000, db 0
image_end:
