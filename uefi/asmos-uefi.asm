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
BS_ALLOC_PAGES  equ 40
BS_FREE_PAGES   equ 48
BS_GET_MEMMAP   equ 56
BS_ALLOC_POOL   equ 64
BS_FREE_POOL    equ 72
BS_WAIT_EVENT   equ 96
BS_HANDLE_PROT  equ 152
BS_WATCHDOG     equ 256
BS_LOCATE_HBUF  equ 312
BS_LOCATE_PROT  equ 320
BLKIO_MEDIA     equ 8
BLKIO_READ      equ 24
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
    call fs_init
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

; RAX = value (64-bit), RDI = buffer -> digits written, RDI advanced
itoa_dec:
    push rax
    push rbx
    push rcx
    push rdx
    mov ebx, 10
    xor ecx, ecx
.div:
    xor edx, edx
    div rbx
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
    call con_puts
    cmp byte [mounted], 0
    je .no_fs
    lea rsi, [s_fs_banner]
    call con_puts
    call print_label
    lea rsi, [s_fs_banner2]
    jmp con_puts
.no_fs:
    lea rsi, [s_no_fs_banner]
    jmp con_puts

shell:
.prompt:
    lea rsi, [s_prompt]
    mov eax, 0x50FA7B
    call con_puts_color
    cmp byte [mounted], 0
    je .prompt_end
    mov al, ':'
    call con_putc
    call print_cwd_colored
.prompt_end:
    lea rsi, [s_prompt_end]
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
    test ecx, ecx               ; drop trailing spaces
    jz .terminated
    cmp byte [rbx + rcx - 1], ' '
    jne .terminated
    dec ecx
    jmp .enter
.terminated:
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

; =============================================================================
;  FAT32 file system driver (read-only)
;
;  Disks are reached through the UEFI Block I/O protocol, which the firmware
;  provides for every disk and every partition on it. Each one whose first
;  sector is a FAT32 boot sector is a volume. Everything above raw sector
;  reads - BPB, FAT cluster chains, directories, long file names (VFAT) and
;  8.3 short names - is handled here, not by the firmware.
; =============================================================================
FAT32_SIG equ 0x2020203233544146    ; "FAT32   "
MAX_VOLS  equ 8
PATH_MAX  equ 256
CAT_MAX   equ 65536                 ; cat prints at most this many bytes
BIG_PAGES equ 32                    ; 128 KB bulk-read buffer

; Allocate the I/O buffers, find FAT32 volumes, mount the first one.
fs_init:
    SAVE
    lea r9, [sector_buf]
    call alloc_page
    jc .done
    lea r9, [fat_buf]
    call alloc_page
    jc .done
    xor ecx, ecx                ; 128 KB buffer for reading the FAT in bulk
    mov edx, 2
    mov r8d, BIG_PAGES
    lea r9, [big_buf]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    call scan_volumes
    cmp dword [vol_count], 0
    je .done
    xor eax, eax
    call fs_mount
.done:
    RESTORE
    ret

; R9 = where to store the address of one new 4 KB page. CF=1 on failure.
alloc_page:
    push rax
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    xor ecx, ecx                ; AllocateAnyPages
    mov edx, 2                  ; EfiLoaderData
    mov r8d, 1
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    neg rax                     ; CF = (status != 0)
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rax
    ret

; RBX = Block I/O protocol. Reads its first block into sector_buf.
; ZF=1 if it holds a FAT32 boot sector.
probe:
    SAVE
    mov rax, [rbx + BLKIO_MEDIA]
    cmp byte [rax + 5], 0       ; MediaPresent
    je .no
    mov r9d, [rax + 12]         ; BlockSize
    cmp r9d, 512
    jb .no
    cmp r9d, 4096
    ja .no
    mov rcx, rbx
    mov edx, [rax]              ; MediaId
    xor r8d, r8d                ; LBA 0
    mov r10, [sector_buf]
    EFI5 [rbx + BLKIO_READ], r10
    test rax, rax
    jnz .no
    mov rax, [sector_buf]
    cmp word [rax + 510], 0xAA55
    jne .no
    cmp word [rax + 17], 0      ; FAT32: no fixed root directory
    jne .no
    cmp word [rax + 22], 0      ; FAT32: 16-bit FAT size is zero
    jne .no
    mov rdx, FAT32_SIG
    cmp [rax + 82], rdx
    jmp .ret
.no:
    xor eax, eax
    inc eax                     ; ZF=0
.ret:
    RESTORE
    ret

; Fill vol_blkio[] with every Block I/O device that holds FAT32.
scan_volumes:
    SAVE
    mov dword [vol_count], 0
    mov ecx, 2                  ; LocateHandleBuffer(ByProtocol, ...)
    lea rdx, [blkio_guid]
    xor r8d, r8d
    lea r9, [handle_count]
    lea r10, [handles_buf]
    mov rax, [bs]
    EFI5 [rax + BS_LOCATE_HBUF], r10
    test rax, rax
    jnz .done
    xor r12d, r12d
.loop:
    cmp r12, [handle_count]
    jae .free
    cmp dword [vol_count], MAX_VOLS
    jae .free
    mov rax, [handles_buf]
    mov rcx, [rax + r12 * 8]
    lea rdx, [blkio_guid]
    lea r8, [tmp_ptr]
    mov rax, [bs]
    EFI [rax + BS_HANDLE_PROT]
    test rax, rax
    jnz .next
    mov rbx, [tmp_ptr]
    call probe
    jnz .next
    mov eax, [vol_count]
    lea rdx, [vol_blkio]
    mov [rdx + rax * 8], rbx
    inc dword [vol_count]
.next:
    inc r12
    jmp .loop
.free:
    mov rcx, [handles_buf]
    mov rax, [bs]
    EFI [rax + BS_FREE_POOL]
.done:
    RESTORE
    ret

; ECX = value -> ECX = log2(value), CF=1 if not a power of two (or zero)
log2_exact:
    push rax
    test ecx, ecx
    jz .bad
    lea eax, [ecx - 1]
    test eax, ecx
    jnz .bad
    bsf ecx, ecx
    pop rax
    clc
    ret
.bad:
    pop rax
    stc
    ret

; EAX = volume index. CF=1 on failure.
fs_mount:
    SAVE
    cmp eax, [vol_count]
    jae .fail
    mov r14d, eax
    lea rdx, [vol_blkio]
    mov rbx, [rdx + rax * 8]
    call probe
    jnz .fail
    mov rsi, [sector_buf]
    movzx ecx, word [rsi + 11]  ; bytes per sector
    call log2_exact
    jc .fail
    cmp ecx, 9
    jb .fail
    cmp ecx, 12
    ja .fail
    mov rax, [rbx + BLKIO_MEDIA]
    mov edx, [rax + 12]
    bsf edx, edx                ; log2(device block size)
    cmp ecx, edx
    jb .fail
    mov r13d, ecx               ; bytes/sector shift
    movzx ecx, byte [rsi + 13]  ; sectors per cluster
    call log2_exact
    jc .fail
    mov r8d, ecx
    lea r9d, [r13 + r8]
    cmp r9d, 25
    ja .fail
    cmp byte [rsi + 16], 0      ; number of FATs
    je .fail

    mov byte [mounted], 0
    mov [m_blkio], rbx
    mov r10d, [rax]
    mov [m_media_id], r10d
    mov [m_blk_shift], dl
    mov [m_bps_shift], r13b
    mov [m_spc_shift], r8b
    mov ecx, r9d
    mov eax, 1
    shl rax, cl
    mov [m_cs], rax
    movzx eax, word [rsi + 14]  ; reserved sectors: the first FAT follows
    mov [m_fat_off], eax
    movzx ecx, byte [rsi + 16]
    imul ecx, [rsi + 36]        ; FATs * sectors per FAT
    add eax, ecx
    mov [m_data_off], eax       ; cluster 2 starts here
    mov ecx, [rsi + 32]         ; total sectors
    mov [m_vol_len], rcx
    sub ecx, eax
    jb .fail
    mov edx, ecx
    mov cl, r8b
    shr edx, cl
    mov [m_clusters], edx
    mov eax, [rsi + 44]
    mov [m_root], eax
    mov eax, [rsi + 67]
    mov [m_serial], eax
    mov [m_index], r14d
    lea rdx, [rsi + 71]         ; label from the boot sector (the root
    call set_label              ; directory's label entry overrides it)

    cmp qword [clus_buf], 0     ; (re)allocate the cluster buffer
    je .alloc
    mov rcx, [clus_buf]
    mov rdx, [clus_pages]
    mov rax, [bs]
    EFI [rax + BS_FREE_PAGES]
    mov qword [clus_buf], 0
.alloc:
    mov rax, [m_cs]
    add rax, 4095
    shr rax, 12
    mov [clus_pages], rax
    xor ecx, ecx
    mov edx, 2
    mov r8, rax
    lea r9, [clus_buf]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jnz .nomem

    mov qword [fat_cached], -1
    mov byte [cwd_path], 0
    mov byte [mounted], 1
    mov eax, [m_root]           ; scanning the root picks up the label
    mov rdx, -1
    lea r15, [cb_none]
    call dir_iter
    RESTORE
    clc
    ret
.nomem:
    mov qword [clus_buf], 0
.fail:
    RESTORE
    stc
    ret

cb_none:
    clc
    ret

; RDX = 11 space-padded characters -> m_label (trailing spaces removed,
; "NO NAME" treated as no label)
set_label:
    SAVE
    lea rdi, [m_label]
    xor ecx, ecx
    xor ebx, ebx                ; length up to the last non-space
.l:
    mov al, [rdx + rcx]
    cmp al, 32
    jb .q
    cmp al, 126
    jbe .ok
.q:
    mov al, '?'
.ok:
    mov [rdi + rcx], al
    inc ecx
    cmp al, ' '
    je .space
    mov ebx, ecx
.space:
    cmp ecx, 11
    jb .l
    mov byte [rdi + rbx], 0
    mov rax, 'NO NAME'
    cmp [rdi], rax
    jne .done
    mov byte [rdi], 0
.done:
    RESTORE
    ret

; RAX = first sector, ECX = sector count, RDI = destination. CF=1 on error.
vol_read:
    SAVE
    mov r10, rdi
    mov r11d, ecx
    mov cl, [m_bps_shift]
    shl rax, cl                 ; byte offset
    shl r11, cl                 ; byte count
    mov cl, [m_blk_shift]
    shr rax, cl                 ; device LBA
    mov r8, rax
    mov r9, r11
    mov rcx, [m_blkio]
    mov edx, [m_media_id]
    EFI5 [rcx + BLKIO_READ], r10
    mov [io_status], rax
    RESTORE
    push rax
    mov rax, [io_status]
    neg rax                     ; CF = (status != 0)
    pop rax
    ret

; EAX = cluster -> EAX = next cluster from the FAT (0x0FFFFFFF on error)
fat_next:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    mov ebx, eax
    shl rbx, 2                  ; byte offset into the FAT
    mov cl, [m_bps_shift]
    mov rax, rbx
    shr rax, cl
    mov edx, [m_fat_off]
    add rax, rdx                ; FAT sector
    mov edx, 1
    shl rdx, cl
    dec rdx
    and rbx, rdx                ; offset within that sector
    cmp rax, [fat_cached]
    je .have
    mov rdi, [fat_buf]
    mov ecx, 1
    call vol_read
    jc .err
    mov [fat_cached], rax
.have:
    mov rsi, [fat_buf]
    mov eax, [rsi + rbx]
    and eax, 0x0FFFFFFF         ; FAT32 entries are 28 bits
    jmp .ret
.err:
    mov qword [fat_cached], -1
    mov eax, 0x0FFFFFFF
.ret:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; Start reading a cluster chain. EAX = first cluster,
; RDX = length in bytes (-1 = follow the chain to its end, for folders).
stream_start:
    mov [st_cluster], eax
    mov [st_left], rdx
    ret

; Read the chain's next cluster into clus_buf.
; RCX = number of valid bytes (0 = end of chain). CF=1 on I/O error.
stream_next:
    push rax
    push rdx
    push rdi
    cmp qword [st_left], 0
    je .end
    mov eax, [st_cluster]
    cmp eax, 2
    jb .end
    mov edx, [m_clusters]
    add edx, 2
    cmp eax, edx                ; also stops at end-of-chain and bad marks
    jae .end
    sub eax, 2                  ; sector = data + (cluster - 2) * sectors/cluster
    movzx ecx, byte [m_spc_shift]
    mov edx, 1
    shl edx, cl
    shl rax, cl
    mov ecx, [m_data_off]
    add rax, rcx
    mov ecx, edx
    mov rdi, [clus_buf]
    call vol_read
    jc .err
    mov rcx, [m_cs]
    mov rax, [st_left]
    cmp rax, rcx
    jae .full
    mov rcx, rax
.full:
    sub [st_left], rcx
    mov eax, [st_cluster]
    call fat_next
    mov [st_cluster], eax
    clc
    jmp .ret
.end:
    xor ecx, ecx
    clc
    jmp .ret
.err:
    xor ecx, ecx
    stc
.ret:
    pop rdi
    pop rdx
    pop rax
    ret

; Walk a directory. EAX = first cluster, RDX = length (-1 for folders),
; R15 = callback. For each file/folder (not "." and ".."), the entry is
; decoded into ent_name, ent_attr, ent_cluster and ent_size and the callback
; is called; it returns CF=1 to stop early. Returns CF=1 on an I/O error.
dir_iter:
    SAVE
    call stream_start
    mov byte [lfn_valid], 0
.cluster:
    call stream_next
    jc .err
    test rcx, rcx
    jz .done
    mov rsi, [clus_buf]
    lea r13, [rsi + rcx]
.entry:
    cmp rsi, r13
    jae .cluster
    movzx eax, byte [rsi]
    test eax, eax
    jz .done                    ; end-of-directory marker
    cmp eax, 0xE5
    je .reset                   ; deleted entry
    movzx edx, byte [rsi + 11]  ; attributes
    mov ecx, edx
    and ecx, 0x3F
    cmp ecx, 0x0F
    je .lfn
    test edx, 0x08
    jnz .volume_label
    cmp eax, '.'
    je .reset                   ; "." and ".."

    ; --- short (8.3) entry: the actual file or folder ---
    mov [ent_attr], edx
    movzx eax, word [rsi + 20]  ; cluster high word
    shl eax, 16
    mov ax, [rsi + 26]          ; cluster low word
    mov [ent_cluster], eax
    mov eax, [rsi + 28]
    mov [ent_size], rax
    cmp byte [lfn_valid], 0     ; use the long name if it belongs here
    je .short_name
    cmp dword [lfn_next], 0
    jne .short_name
    xor eax, eax                ; checksum of the 11-byte short name
    xor ecx, ecx
.csum:
    ror al, 1
    add al, [rsi + rcx]
    inc ecx
    cmp ecx, 11
    jb .csum
    cmp al, [lfn_csum]
    jne .short_name
    mov eax, [lfn_total]
    lea rdi, [ent_name]
    mov byte [rdi + rax], 0
    jmp .emit
.short_name:
    call build_short_name
.emit:
    mov byte [lfn_valid], 0
    call r15
    jc .done
    jmp .next

.lfn:                           ; long-name entry (13 UTF-16 chars each)
    mov ecx, eax
    and ecx, 0x1F               ; sequence number
    test eax, 0x40              ; first physical entry = last part of name
    jz .lfn_more
    test ecx, ecx
    jz .reset
    cmp ecx, 19
    ja .reset
    mov byte [lfn_valid], 1
    mov [lfn_next], ecx
    imul edx, ecx, 13
    mov [lfn_total], edx
    mov dl, [rsi + 13]
    mov [lfn_csum], dl
    jmp .lfn_check
.lfn_more:
    cmp byte [lfn_valid], 0
    je .next
.lfn_check:
    cmp ecx, [lfn_next]
    jne .reset
    mov dl, [rsi + 13]
    cmp dl, [lfn_csum]
    jne .reset
    dec ecx
    imul ecx, ecx, 13
    lea rdi, [ent_name]
    add rdi, rcx
    lea rdx, [lfn_offsets]
    xor ecx, ecx
.lfn_char:
    movzx r8d, byte [rdx + rcx]
    movzx eax, word [rsi + r8]
    cmp eax, 0xFFFF             ; padding after the terminator
    je .lfn_zero
    test eax, eax
    jz .lfn_store
    cmp eax, 32
    jb .lfn_q
    cmp eax, 127
    jb .lfn_store
.lfn_q:
    mov eax, '?'                ; non-ASCII characters show as '?'
    jmp .lfn_store
.lfn_zero:
    xor eax, eax
.lfn_store:
    mov [rdi + rcx], al
    inc ecx
    cmp ecx, 13
    jb .lfn_char
    dec dword [lfn_next]
    jmp .next

.volume_label:
    lea rdx, [rsi]
    call set_label
.reset:
    mov byte [lfn_valid], 0
.next:
    add rsi, 32
    jmp .entry
.done:
    RESTORE
    clc
    ret
.err:
    RESTORE
    stc
    ret

; RSI = short directory entry -> ent_name as "NAME.EXT", honouring the
; lower-case flags Windows stores in byte 12.
build_short_name:
    SAVE
    lea rdi, [ent_name]
    mov r8b, [rsi + 12]
    xor ecx, ecx                ; base name: up to 8, trailing spaces dropped
    mov ebx, 8
.base_end:
    cmp byte [rsi + rbx - 1], ' '
    jne .base
    dec ebx
    jnz .base_end
.base:
    cmp ecx, ebx
    jae .ext
    mov al, [rsi + rcx]
    test r8b, 0x08
    call short_char
    stosb
    inc ecx
    jmp .base
.ext:
    mov ebx, 11                 ; extension: up to 3
.ext_end:
    cmp ebx, 8
    je .end
    cmp byte [rsi + rbx - 1], ' '
    jne .dot
    dec ebx
    jmp .ext_end
.dot:
    mov al, '.'
    stosb
    mov ecx, 8
.ext_char:
    cmp ecx, ebx
    jae .end
    mov al, [rsi + rcx]
    test r8b, 0x10
    call short_char
    stosb
    inc ecx
    jmp .ext_char
.end:
    mov byte [rdi], 0
    RESTORE
    ret

; AL = short-name byte, ZF=0 to lower-case it -> AL printable
short_char:
    jz .case_done
    cmp al, 'A'
    jb .case_done
    cmp al, 'Z'
    ja .case_done
    add al, 32
.case_done:
    cmp al, 32
    jb .q
    cmp al, 126
    jbe .ok
.q:
    mov al, '?'
.ok:
    ret

; Combine cwd_path with the path at RSI into path_buf, resolving "." and "..".
; Paths are stored as "/a/b", with the root as the empty string.
make_path:
    SAVE
    lea rdi, [path_buf]
    xor ecx, ecx
    cmp byte [rsi], '/'
    je .skip_slash
    lea rdx, [cwd_path]
.copy_cwd:
    mov al, [rdx]
    test al, al
    jz .skip_slash
    mov [rdi + rcx], al
    inc ecx
    inc rdx
    jmp .copy_cwd
.skip_slash:
    cmp byte [rsi], '/'
    jne .component
    inc rsi
    jmp .skip_slash
.component:
    cmp byte [rsi], 0
    je .end
    xor edx, edx
.comp_len:
    mov al, [rsi + rdx]
    test al, al
    jz .comp_end
    cmp al, '/'
    je .comp_end
    inc edx
    jmp .comp_len
.comp_end:
    cmp edx, 1
    jne .not_dot
    cmp byte [rsi], '.'
    je .advance
.not_dot:
    cmp edx, 2
    jne .append
    cmp word [rsi], '..'
    jne .append
.up:
    test ecx, ecx
    jz .advance
    dec ecx
    cmp byte [rdi + rcx], '/'
    jne .up
    jmp .advance
.append:
    lea eax, [ecx + edx + 1]
    cmp eax, PATH_MAX - 1
    jae .advance
    mov byte [rdi + rcx], '/'
    inc ecx
    xor eax, eax
.append_char:
    mov r8b, [rsi + rax]
    mov [rdi + rcx], r8b
    inc ecx
    inc eax
    cmp eax, edx
    jb .append_char
.advance:
    add rsi, rdx
    jmp .skip_slash
.end:
    mov byte [rdi + rcx], 0
    RESTORE
    ret

; RSI = path ("/a/b" form). On success CF=0, res_cluster, res_size and
; res_attr describe it, and canon_buf holds the path with each name spelled
; as it is on disk. CF=1 if not found or on error.
resolve_path:
    SAVE
    mov eax, [m_root]
    mov [res_cluster], eax
    mov qword [res_size], -1
    mov dword [res_attr], 0x10
    xor r12d, r12d              ; length of canon_buf
    mov byte [canon_buf], 0
.component:
    cmp byte [rsi], 0
    je .ok
    inc rsi                     ; skip '/'
    lea rdi, [comp_buf]
    xor ecx, ecx
.copy:
    mov al, [rsi]
    test al, al
    jz .copied
    cmp al, '/'
    je .copied
    cmp ecx, 255
    jae .skip
    mov [rdi + rcx], al
    inc ecx
.skip:
    inc rsi
    jmp .copy
.copied:
    mov byte [rdi + rcx], 0
    test dword [res_attr], 0x10 ; only folders can contain things
    jz .fail
    mov byte [found], 0
    mov eax, [res_cluster]
    mov rdx, [res_size]
    lea r15, [cb_match]
    call dir_iter
    jc .fail
    cmp byte [found], 0
    je .fail
    lea rdi, [canon_buf]        ; append "/" + the name as stored on disk
    lea rdx, [ent_name]
    cmp r12d, PATH_MAX - 2
    jae .component
    mov byte [rdi + r12], '/'
    inc r12d
.canon:
    mov al, [rdx]
    test al, al
    jz .canon_end
    cmp r12d, PATH_MAX - 1
    jae .canon_end
    mov [rdi + r12], al
    inc r12d
    inc rdx
    jmp .canon
.canon_end:
    mov byte [rdi + r12], 0
    jmp .component
.ok:
    RESTORE
    clc
    ret
.fail:
    RESTORE
    stc
    ret

; dir_iter callback: case-insensitive compare of ent_name with comp_buf
cb_match:
    SAVE
    lea rsi, [ent_name]
    lea rdi, [comp_buf]
.l:
    mov al, [rsi]
    mov bl, [rdi]
    cmp al, 'a'
    jb .a_ok
    cmp al, 'z'
    ja .a_ok
    sub al, 32
.a_ok:
    cmp bl, 'a'
    jb .b_ok
    cmp bl, 'z'
    ja .b_ok
    sub bl, 32
.b_ok:
    cmp al, bl
    jne .no
    test al, al
    jz .yes
    inc rsi
    inc rdi
    jmp .l
.yes:
    mov eax, [ent_cluster]
    test eax, eax               ; cluster 0 in a folder entry = the root
    jnz .cl
    test dword [ent_attr], 0x10
    jz .cl
    mov eax, [m_root]
.cl:
    mov [res_cluster], eax
    mov rax, [ent_size]
    test dword [ent_attr], 0x10
    jz .size
    mov rax, -1                 ; folders: follow the chain
.size:
    mov [res_size], rax
    mov eax, [ent_attr]
    mov [res_attr], eax
    mov byte [found], 1
    RESTORE
    stc
    ret
.no:
    RESTORE
    clc
    ret

; ---- file system helpers for the shell ----

; CF=1 (with a message) if no volume is mounted
need_mount:
    cmp byte [mounted], 0
    jne .ok
    push rsi
    lea rsi, [s_not_mounted]
    call con_puts
    pop rsi
    stc
    ret
.ok:
    clc
    ret

print_label:
    push rsi
    lea rsi, [m_label]
    cmp byte [rsi], 0
    jne .p
    lea rsi, [s_no_label]
.p:
    call con_puts
    pop rsi
    ret

print_cwd_colored:
    push rax
    push rsi
    lea rsi, [cwd_path]
    cmp byte [rsi], 0
    jne .p
    lea rsi, [s_slash]
.p:
    mov eax, 0x7FDBFF
    call con_puts_color
    pop rsi
    pop rax
    ret

; RAX = value, ECX = field width: right-aligned decimal
con_print_dec_pad:
    SAVE
    lea rdi, [num_buf]
    call itoa_dec
    lea rdx, [num_buf]
    sub rdi, rdx                ; digits
    sub ecx, edi
    jle .digits
.pad:
    mov al, ' '
    call con_putc
    dec ecx
    jnz .pad
.digits:
    lea rsi, [num_buf]
    call con_puts
    RESTORE
    ret

; RAX = bytes -> printed as "N MB" (or "N KB" when small)
print_size:
    push rax
    push rsi
    cmp rax, 1 << 20
    jb .kb
    shr rax, 20
    call con_print_dec
    lea rsi, [s_mb]
    jmp .unit
.kb:
    shr rax, 10
    call con_print_dec
    lea rsi, [s_kb]
.unit:
    call con_puts
    pop rsi
    pop rax
    ret

; Resolve the shell argument at RSI. CF=1 (with a message) if not found.
resolve_arg:
    call make_path
    push rsi
    lea rsi, [path_buf]
    call resolve_path
    pop rsi
    jnc .ok
    push rsi
    lea rsi, [s_not_found]
    call con_puts
    pop rsi
    call con_puts
    mov al, 10
    call con_putc
    stc
.ok:
    ret

io_error:
    lea rsi, [s_io_error]
    jmp con_puts

; ---- file system commands ----

cmd_disks:
    call scan_volumes
    cmp dword [vol_count], 0
    jne .list
    lea rsi, [s_no_vols]
    jmp con_puts
.list:
    xor r12d, r12d
.vol:
    cmp r12d, [vol_count]
    jae .done
    lea rdx, [vol_blkio]
    mov rbx, [rdx + r12 * 8]
    call probe
    jnz .next
    lea rsi, [s_two_spaces]
    call con_puts
    mov eax, r12d
    call con_print_dec
    lea rsi, [s_vol_line]
    call con_puts
    mov rsi, [sector_buf]
    mov eax, [rsi + 32]         ; total sectors * bytes per sector
    movzx ecx, word [rsi + 11]
    imul rax, rcx
    call print_size
    lea rsi, [s_serial]
    call con_puts
    mov rsi, [sector_buf]
    mov eax, [rsi + 67]
    mov ecx, 8
    call con_print_hex
    cmp byte [mounted], 0
    je .eol
    cmp rbx, [m_blkio]
    jne .eol
    lea rsi, [s_mounted_tag]
    call con_puts
.eol:
    mov al, 10
    call con_putc
.next:
    inc r12d
    jmp .vol
.done:
    ret

cmd_mount:
    xor eax, eax                ; parse the volume number
    xor ecx, ecx
.digit:
    movzx edx, byte [rsi]
    sub edx, '0'
    cmp edx, 9
    ja .parsed
    imul eax, eax, 10
    add eax, edx
    inc rsi
    inc ecx
    jmp .digit
.parsed:
    test ecx, ecx
    jz .usage
    call fs_mount
    jc .fail
    lea rsi, [s_mounted_msg]
    call con_puts
    call print_label
    mov al, 10
    jmp con_putc
.usage:
    lea rsi, [s_mount_usage]
    jmp con_puts
.fail:
    lea rsi, [s_mount_fail]
    jmp con_puts

cmd_pwd:
    call need_mount
    jc .ret
    call print_cwd_colored
    mov al, 10
    call con_putc
.ret:
    ret

cmd_cd:
    call need_mount
    jc .ret
    cmp byte [rsi], 0
    jne .arg
    lea rsi, [s_slash]          ; "cd" alone goes to the root
.arg:
    call resolve_arg
    jc .ret
    test dword [res_attr], 0x10
    jz .not_dir
    lea rsi, [canon_buf]        ; keep the real capitalisation
    lea rdi, [cwd_path]
.copy:
    lodsb
    stosb
    test al, al
    jnz .copy
.ret:
    ret
.not_dir:
    lea rsi, [s_not_dir]
    jmp con_puts

cmd_ls:
    call need_mount
    jc .ret
    call resolve_arg
    jc .ret
    test dword [res_attr], 0x10
    jz .not_dir
    mov dword [ls_count], 0
    mov eax, [res_cluster]
    mov rdx, [res_size]
    lea r15, [cb_ls]
    call dir_iter
    jc io_error
    cmp dword [ls_count], 0
    jne .ret
    lea rsi, [s_empty]
    call con_puts
.ret:
    ret
.not_dir:
    lea rsi, [s_not_dir]
    jmp con_puts

cb_ls:
    SAVE
    inc dword [ls_count]
    test dword [ent_attr], 0x10
    jz .file
    lea rsi, [s_dir_tag]
    call con_puts
    lea rsi, [ent_name]
    mov eax, 0x7FDBFF
    call con_puts_color
    mov al, '/'
    call con_putc
    jmp .eol
.file:
    mov rax, [ent_size]
    mov ecx, 14
    call con_print_dec_pad
    lea rsi, [s_two_spaces]
    call con_puts
    lea rsi, [ent_name]
    call con_puts
.eol:
    mov al, 10
    call con_putc
    RESTORE
    clc
    ret

cmd_cat:
    call need_mount
    jc .ret
    cmp byte [rsi], 0
    je .usage
    call resolve_arg
    jc .ret
    test dword [res_attr], 0x10
    jnz .is_dir
    mov eax, [res_cluster]
    mov rdx, [res_size]
    call stream_start
    xor r12d, r12d              ; bytes printed
.chunk:
    call stream_next
    jc .io
    test rcx, rcx
    jz .done
    mov rsi, [clus_buf]
.byte:
    cmp r12d, CAT_MAX
    jae .truncated
    lodsb
    inc r12d
    cmp al, 13
    je .skip
    cmp al, 10
    je .out
    cmp al, 9
    jne .not_tab
    mov al, ' '
    call con_putc
    call con_putc
    call con_putc
    jmp .out
.not_tab:
    cmp al, 32
    jb .dot
    cmp al, 126
    jbe .out
.dot:
    mov al, '.'
.out:
    call con_putc
.skip:
    dec rcx
    jnz .byte
    jmp .chunk
.truncated:
    lea rsi, [s_truncated]
    call con_puts
    mov rax, [res_size]
    call con_print_dec
    lea rsi, [s_bytes_close]
    call con_puts
.done:
    cmp dword [cur_col], 0
    je .ret
    mov al, 10
    call con_putc
.ret:
    ret
.io:
    call io_error
    jmp .done
.usage:
    lea rsi, [s_cat_usage]
    jmp con_puts
.is_dir:
    lea rsi, [s_is_dir]
    jmp con_puts

cmd_vol:
    call need_mount
    jc .ret
    lea rsi, [s_v_label]
    call con_puts
    call print_label
    lea rsi, [s_v_index]
    call con_puts
    mov eax, [m_index]
    call con_print_dec
    lea rsi, [s_v_serial]
    call con_puts
    mov eax, [m_serial]
    mov ecx, 8
    call con_print_hex
    lea rsi, [s_v_size]
    call con_puts
    mov rax, [m_vol_len]
    mov cl, [m_bps_shift]
    shl rax, cl
    call print_size
    lea rsi, [s_v_cluster]
    call con_puts
    mov rax, [m_cs]
    call con_print_dec
    lea rsi, [s_bytes]
    call con_puts
    lea rsi, [s_v_clusters]
    call con_puts
    mov eax, [m_clusters]
    call con_print_dec

    ; count free clusters by reading the whole FAT in 128 KB chunks
    ; (or a cluster at a time if that buffer could not be allocated);
    ; FAT entries 0 and 1 are reserved
    mov rbx, [big_buf]
    mov r15d, BIG_PAGES * 4096
    test rbx, rbx
    jnz .have_buf
    mov rbx, [clus_buf]
    mov r15, [m_cs]
.have_buf:
    mov r8, r15
    shr r8, 2                   ; entries per chunk
    mov cl, [m_bps_shift]
    shr r15, cl                 ; sectors per chunk
    xor r12d, r12d              ; free clusters
    xor r13d, r13d              ; FAT entry index
    mov r14d, [m_clusters]
    add r14d, 2                 ; entries to examine
    mov eax, [m_fat_off]        ; RAX = next FAT sector
.chunk:
    cmp r13d, r14d
    jae .counted
    mov ecx, r15d
    mov rdi, rbx
    call vol_read
    jc .eol
    add rax, r15
    mov rsi, rbx
    mov rcx, r8
.entry:
    cmp r13d, 2
    jb .used
    test dword [rsi], 0x0FFFFFFF
    jnz .used
    inc r12d
.used:
    add rsi, 4
    inc r13d
    cmp r13d, r14d
    jae .counted
    dec rcx
    jnz .entry
    jmp .chunk
.counted:
    lea rsi, [s_v_used]
    call con_puts
    mov eax, [m_clusters]
    sub rax, r12
    imul rax, [m_cs]
    call print_size
    lea rsi, [s_v_free]
    call con_puts
    mov rax, r12
    imul rax, [m_cs]
    call print_size
.eol:
    mov al, 10
    call con_putc
.ret:
    ret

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

blkio_guid:                     ; EFI_BLOCK_IO_PROTOCOL
    dd 0x964E5B21
    dw 0x6459, 0x11D2
    db 0x8E, 0x39, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B

; ---- FAT32 driver state ----
vol_count    dd 0
vol_blkio    times MAX_VOLS dq 0
handles_buf  dq 0
handle_count dq 0
sector_buf   dq 0               ; 4 KB page: boot sectors
fat_buf      dq 0               ; 4 KB page: one cached FAT sector
fat_cached   dq -1
clus_buf     dq 0               ; one cluster
clus_pages   dq 0
io_status    dq 0
mounted      db 0
m_blkio      dq 0
m_media_id   dd 0
m_blk_shift  db 0
m_bps_shift  db 0
m_spc_shift  db 0
m_cs         dq 0               ; cluster size in bytes
m_fat_off    dd 0               ; first FAT sector
m_data_off   dd 0               ; first sector of cluster 2
m_clusters   dd 0
m_root       dd 0
m_serial     dd 0
m_vol_len    dq 0               ; sectors
m_index      dd 0
m_label      times 16 db 0
st_cluster   dd 0
st_left      dq 0
lfn_valid    db 0
lfn_csum     db 0
lfn_next     dd 0
lfn_total    dd 0
lfn_offsets  db 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30
ent_attr     dd 0
ent_cluster  dd 0
ent_size     dq 0
ent_name     times 264 db 0
res_cluster  dd 0
res_attr     dd 0
res_size     dq 0
found        db 0
ls_count     dd 0
comp_buf     times 256 db 0
path_buf     times PATH_MAX db 0
canon_buf    times PATH_MAX db 0
big_buf      dq 0
cwd_path     times PATH_MAX db 0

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
    dd s_c_disks,    cmd_disks
    dd s_c_mount,    cmd_mount
    dd s_c_ls,       cmd_ls
    dd s_c_dir,      cmd_ls
    dd s_c_cd,       cmd_cd
    dd s_c_pwd,      cmd_pwd
    dd s_c_cat,      cmd_cat
    dd s_c_type,     cmd_cat
    dd s_c_vol,      cmd_vol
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
s_prompt   db 'asmos', 0
s_prompt_end db '> ', 0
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
           db '  ls [P]    list a folder (also: dir)', 10
           db '  cd P      change folder ("cd .." goes up, "cd" alone to the root)', 10
           db '  pwd       show the current folder', 10
           db '  cat F     print a text file (also: type)', 10
           db '  vol       volume details and free space', 10
           db '  disks     list FAT32 volumes (rescans for new drives)', 10
           db '  mount N   switch to volume N from "disks"', 10
           db '  clear     clear the terminal', 10
           db '  about     about AsmOS', 10
           db '  reboot    restart the machine', 10
           db '  shutdown  power off', 10
           db '  exit      return to the UEFI firmware', 10, 0
s_about    db 'AsmOS for UEFI: a PE32+ UEFI application written entirely in', 10
           db 'NASM, header included. Display driver on the UEFI Graphics', 10
           db 'Output Protocol framebuffer with a RAM back buffer. Its own', 10
           db 'read-only FAT32 driver (long file names included) on top of', 10
           db 'UEFI Block I/O. No C, no libraries, no linker.', 10, 0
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
s_kb       db ' KB', 0
s_i_kernel db 10, 'OS image size  : ', 0
s_time     db 'Time: ', 0
s_press_key db ' Press any key to return ', 0

s_fs_banner    db 'FAT32 volume mounted: ', 0
s_fs_banner2   db '. Try "ls", "cd" and "cat".', 10, 10, 0
s_no_fs_banner db 'No FAT32 volume found. Plug one in and type "disks".', 10, 10, 0
s_not_mounted  db 'No FAT32 volume mounted. Use "disks" and "mount N".', 10, 0
s_no_label     db '(no label)', 0
s_slash        db '/', 0
s_not_found    db 'Not found: ', 0
s_io_error     db 'Disk read error.', 10, 0
s_no_vols      db 'No FAT32 volumes found.', 10, 0
s_two_spaces   db '  ', 0
s_vol_line     db ': FAT32, ', 0
s_serial       db ', serial ', 0
s_mounted_tag  db '  (mounted)', 0
s_mounted_msg  db 'Mounted ', 0
s_mount_usage  db 'Usage: mount N   (see "disks" for the numbers)', 10, 0
s_mount_fail   db 'Could not mount that volume.', 10, 0
s_not_dir      db 'Not a folder.', 10, 0
s_is_dir       db 'That is a folder; use "ls" or "cd".', 10, 0
s_empty        db '(empty)', 10, 0
s_dir_tag      db '         <DIR>  ', 0
s_truncated    db 10, '... (stopped after 64 KB; the file is ', 0
s_bytes_close  db ' bytes)', 10, 0
s_cat_usage    db 'Usage: cat FILE', 10, 0
s_v_label      db 'Label          : ', 0
s_v_index      db 10, 'Volume number  : ', 0
s_v_serial     db 10, 'Serial         : ', 0
s_v_size       db 10, 'Size           : ', 0
s_v_cluster    db 10, 'Cluster size   : ', 0
s_v_clusters   db 10, 'Clusters       : ', 0
s_v_used       db 10, 'Used           : ', 0
s_v_free       db 10, 'Free           : ', 0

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
s_c_disks    db 'disks', 0
s_c_mount    db 'mount', 0
s_c_ls       db 'ls', 0
s_c_dir      db 'dir', 0
s_c_cd       db 'cd', 0
s_c_pwd      db 'pwd', 0
s_c_cat      db 'cat', 0
s_c_type     db 'type', 0
s_c_vol      db 'vol', 0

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
