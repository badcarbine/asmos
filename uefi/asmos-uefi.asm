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
;    * Desktop ("gui"): file manager, clock and program launcher. Its look is
;      inspired by "BoilerPlate", a Kaleidoscope scheme by timechanic
;      industries (1998); the artwork is original and drawn in code.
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
BS_STALL        equ 248
BS_WATCHDOG     equ 256
BS_CONNECT      equ 264
BS_INSTALL_PROT equ 128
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
    call nb_connect             ; started from the network: wake the drives
    call fs_init
    call exec_init
    call draw_desktop
    call con_clear
    call print_banner
    call netboot_sync           ; started from the network: update the drive
    call netboot_mount
    call autorun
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
    cmp byte [defer_flush], 0   ; the desktop draws in batches
    jne .ret
    SAVE
    mov r8d, ecx
    call pixel_addr
    mov rsi, rdi
    sub rdi, [back]
    add rdi, [fb_addr]
.row:
    push rsi
    push rdi
    mov ecx, r8d                ; 8 bytes a time: half the bus writes
    shr ecx, 1
    rep movsq
    test r8d, 1
    jz .even
    movsd
.even:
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
    cmp dl, 13
    je .cr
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
    jmp .done
.cr:                            ; back to the start of the line, text kept
    mov dword [cur_col], 0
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
    push rbx
    call nb_pxe                 ; started from the network: the drive may
    pop rbx                     ; come from the Mac in a moment
    jnc .r
    lea rsi, [s_no_fs_banner]
    jmp con_puts
.r:
    ret

; At boot: run the first line of \autorun.txt (an empty file turns this
; off), or else /programs/qwen.bin if it is there - unless a key is pressed
; within 3 seconds.
autorun:
    SAVE
    cmp byte [mounted], 0
    je .ret
    lea rdi, [s_ar_file]
    call api_load_file
    test rax, rax
    jz .default
    mov rsi, rax                ; first line into line_buf
    lea rdi, [line_buf]
    xor ecx, ecx
.cp:
    mov al, [rsi + rcx]
    cmp al, 13
    jbe .cpd
    cmp ecx, LINE_MAX
    jae .cpd
    mov [rdi + rcx], al
    inc ecx
    jmp .cp
.cpd:
    test ecx, ecx               ; drop trailing spaces
    jz .cpt
    cmp byte [rdi + rcx - 1], ' '
    ja .cpt
    dec ecx
    jmp .cpd
.cpt:
    mov byte [rdi + rcx], 0
    call free_loaded_files
    test ecx, ecx
    jz .ret                     ; empty: autorun off
    jmp .ask
.default:
    call ar_find                ; on this drive, or another one
    jnc .found
    lea rsi, [s_ar_none]        ; say so, so it is clear why
    call con_puts
    jmp .ret
.found:
    lea rdi, [line_buf]         ; "run " + where it was found
    mov dword [rdi], 'run '
    add rdi, 4
.dc:
    lodsb
    stosb
    test al, al
    jnz .dc
.ask:
.flush:                         ; keys typed before now don't count
    call gui_readkey
    test eax, eax
    jnz .flush
    lea rsi, [s_ar_start]
    mov eax, 0x7FDBFF
    call con_puts_color
    lea rsi, [line_buf]
    call con_puts
    lea rsi, [s_ar_hint]
    call con_puts
    mov ebx, 30                 ; 3 s in steps of 0.1 s
.wait:
    call gui_readkey
    test eax, eax
    jnz .cancel
    mov ecx, 100000
    mov rax, [bs]
    EFI [rax + BS_STALL]
    dec ebx
    jnz .wait
    mov al, 10
    call con_putc
    call run_command
    call after_run
    jmp .ret
.cancel:
    lea rsi, [s_ar_cancel]
    call con_puts
.ret:
    RESTORE
    ret

; Is /programs/qwen.bin on the mounted volume? If not, try the others
; and stay on the first that has it (else back to the first one).
; -> CF=1 if none has it
ar_find:
    SAVE
    call ar_have
    jnc .ok
    mov r12d, [m_index]
    xor ebx, ebx
.v:
    cmp ebx, [vol_count]
    jae .none
    cmp ebx, r12d
    je .n
    mov eax, ebx
    call fs_mount
    jc .n
    call ar_have
    jnc .ok
.n:
    inc ebx
    jmp .v
.none:
    mov eax, r12d
    call fs_mount
    RESTORE
    stc
    ret
.ok:
    mov [ar_path], rsi
    RESTORE
    mov rsi, [ar_path]
    clc
    ret

; -> CF=0 and RSI = path if qwen.bin is in one of the program folders
ar_have:
    cmp byte [mounted], 0
    je .no
    lea rsi, [s_ar_paths]
.l:
    cmp byte [rsi], 0
    je .no
    push rsi
    call make_path
    lea rsi, [path_buf]
    call resolve_path
    pop rsi
    jc .next
    test dword [res_attr], 0x10 ; (not a folder of that name)
    jz .yes
.next:
    lodsb                       ; the next path
    test al, al
    jnz .next
    jmp .l
.yes:
    clc
    ret
.no:
    stc
    ret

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
    call read_line
    call run_command
    call after_run
    jmp .prompt

; Read a line from the keyboard into line_buf (zero-terminated, trailing
; spaces removed), with Backspace editing.
read_line:
    push rax
    push rbx
    push rcx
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
    pop rcx
    pop rbx
    pop rax
    ret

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
    call boot_volume            ; the drive AsmOS was started from, if FAT32
    call fs_mount
    jnc .done
    xor eax, eax                ; else the first one
    call fs_mount
.done:
    RESTORE
    ret

; -> EAX = index of the volume AsmOS booted from (the loaded image's
; device), or 0 if it is not one of them
boot_volume:
    SAVE
    mov dword [tmp_vol], 0
    mov rcx, [image_handle]
    lea rdx, [loaded_image_guid]
    lea r8, [tmp_ptr]
    mov rax, [bs]
    EFI [rax + BS_HANDLE_PROT]
    test rax, rax
    jnz .r
    mov rax, [tmp_ptr]
    mov rax, [rax + 24]         ; DeviceHandle
    xor ecx, ecx
    lea rdx, [vol_handle]
.l:
    cmp ecx, [vol_count]
    jae .r
    cmp [rdx + rcx * 8], rax
    je .f
    inc ecx
    jmp .l
.f:
    mov [tmp_vol], ecx
.r:
    RESTORE
    mov eax, [tmp_vol]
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
    mov rcx, [handles_buf]
    mov rcx, [rcx + r12 * 8]
    lea rdx, [vol_handle]
    mov [rdx + rax * 8], rcx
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

; =============================================================================
;  Catching CPU exceptions in user code
;
;  While a program or a typed instruction runs, AsmOS loads its own copy of
;  the firmware's interrupt table with the CPU-exception entries pointing
;  here. A fault (divide by zero, bad memory access, invalid opcode, ...)
;  then returns to the shell with a message instead of hanging the machine.
; =============================================================================

%macro EXC_STUB 1
exc_stub_%1:
%if %1 = 8 || (%1 >= 10 && %1 <= 14) || %1 = 17
%else
    push 0                      ; dummy error code
%endif
    push %1
    jmp exc_common
%endmacro

EXC_STUB 0
EXC_STUB 1
EXC_STUB 3
EXC_STUB 4
EXC_STUB 5
EXC_STUB 6
EXC_STUB 7
EXC_STUB 10
EXC_STUB 11
EXC_STUB 12
EXC_STUB 13
EXC_STUB 14
EXC_STUB 16
EXC_STUB 17
EXC_STUB 19

; Stack: vector, error code, RIP, CS, RFLAGS, ...
exc_common:
    mov rax, [rsp]
    mov [exc_vector], rax
    mov rax, [rsp + 16]
    mov [exc_rip], rax
    mov rax, cr2
    mov [exc_cr2], rax
    lidt [fw_idtr]
    mov rsp, [recover_rsp]
    jmp [recover_rip]

; Copy the firmware IDT and point the exception vectors at our stubs.
exc_install:
    SAVE
    sidt [fw_idtr]
    movzx ecx, word [fw_idtr]
    inc ecx
    cmp ecx, 4096
    jbe .size_ok
    mov ecx, 4096
.size_ok:
    mov rsi, [fw_idtr + 2]
    mov rdi, [idt_page]
    push rcx
    rep movsb
    pop rcx
    dec ecx
    mov [our_idtr], cx
    mov rax, [idt_page]
    mov [our_idtr + 2], rax
    mov bx, cs
    lea rsi, [exc_vectors]
    lea r8, [img_base]
.loop:
    mov eax, [rsi]
    cmp eax, -1
    je .load
    mov edx, eax
    shl edx, 4
    add edx, 15
    movzx ecx, word [our_idtr]
    cmp edx, ecx
    ja .next
    mov edx, [rsi + 4]
    add rdx, r8                 ; handler address
    mov rdi, [idt_page]
    shl eax, 4
    add rdi, rax
    mov [rdi], dx               ; offset 15..0
    mov [rdi + 2], bx           ; code selector
    mov word [rdi + 4], 0x8E00  ; present, interrupt gate
    shr rdx, 16
    mov [rdi + 6], dx           ; offset 31..16
    shr rdx, 16
    mov [rdi + 8], edx          ; offset 63..32
    mov dword [rdi + 12], 0
.next:
    add rsi, 8
    jmp .loop
.load:
    lidt [our_idtr]
    RESTORE
    ret

exc_remove:
    lidt [fw_idtr]
    ret

; Print "#GP (general protection fault)" for exc_vector
print_exception:
    SAVE
    mov rax, [exc_vector]
    cmp rax, 19
    ja .unknown
    lea rdx, [exc_names]
    mov eax, [rdx + rax * 4]
    test eax, eax
    jz .unknown
    lea rsi, [img_base]
    add rsi, rax
    jmp .p
.unknown:
    lea rsi, [s_exc_unknown]
.p:
    mov eax, 0xFF6B6B
    call con_puts_color
    cmp qword [exc_vector], 14  ; page fault: show the address
    jne .done
    lea rsi, [s_exc_addr]
    call con_puts
    mov rax, [exc_cr2]
    mov ecx, 16
    call con_print_hex
.done:
    RESTORE
    ret

; =============================================================================
;  Program loader: run FILE [arguments]
;
;  A program is a flat binary built with  nasm -f bin  that starts with the
;  8 bytes "ASMOSPRG" (programs/asmos.inc adds them). It is loaded into
;  fresh memory and called at offset 8 with
;      R15 = API table    RSI = argument string
;  and returns with RET (RAX = exit code). See programs/asmos.inc for the API.
; =============================================================================
PROG_MAX equ 1024 * 1024

cmd_run:
    cmp qword [idt_page], 0
    je .no_mem
    call need_mount
    jc .ret
    cmp byte [rsi], 0
    je .usage
    lea rdi, [run_name]         ; first word = file name, rest = arguments
    xor ecx, ecx
.name:
    mov al, [rsi]
    test al, al
    jz .named
    cmp al, ' '
    je .named
    cmp ecx, 255
    jae .name_skip
    mov [rdi + rcx], al
    inc ecx
.name_skip:
    inc rsi
    jmp .name
.named:
    mov byte [rdi + rcx], 0
.args:
    cmp byte [rsi], ' '
    jne .args_done
    inc rsi
    jmp .args
.args_done:
    mov [run_args], rsi
    lea rsi, [run_name]
    call resolve_arg
    jc .ret
    test dword [res_attr], 0x10
    jnz .is_dir
    mov rax, [res_size]
    cmp rax, 8
    jbe .not_prog
    cmp rax, PROG_MAX
    ja .too_big
    add rax, 4095
    shr rax, 12
    mov [prog_pages], rax
    xor ecx, ecx                ; AllocatePages(AnyPages, EfiLoaderCode, ...)
    mov edx, 1                  ; loader *code*: executable memory
    mov r8, rax
    lea r9, [prog_base]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jnz .no_mem

    mov eax, [res_cluster]      ; read the whole file
    mov rdx, [res_size]
    call stream_start
    mov rdi, [prog_base]
.read:
    call stream_next
    jc .io
    test rcx, rcx
    jz .loaded
    mov rsi, [clus_buf]
    rep movsb
    jmp .read
.loaded:
    mov rax, [prog_base]
    mov rdx, 'ASMOSPRG'
    cmp [rax], rdx
    je run_program
    lea rsi, [s_not_prog]
    call con_puts
    jmp run_finish
.io:
    call io_error
    jmp run_finish
.ret:
    ret
.usage:
    lea rsi, [s_run_usage]
    jmp con_puts
.is_dir:
    lea rsi, [s_is_dir]
    jmp con_puts
.not_prog:
    lea rsi, [s_not_prog]
    jmp con_puts
.too_big:
    lea rsi, [s_too_big]
    jmp con_puts
.no_mem:
    lea rsi, [s_no_mem]
    jmp con_puts

run_program:
    SAVE
    pushfq
    pop qword [saved_flags]
    mov [recover_rsp], rsp
    lea rax, [run_crashed]
    mov [recover_rip], rax
    mov byte [gfx_used], 0
    mov byte [ui_used], 0
    call exc_install
    mov [run_rsp], rsp
    and rsp, -16
    lea r15, [api_table]
    mov rsi, [run_args]
    mov rax, [prog_base]
    add rax, 8
    cld
    call rax
run_returned:                   ; normal return, or API exit
    mov rsp, [run_rsp]
    mov [run_exit], rax
    call exc_remove
    push qword [saved_flags]
    popfq
    RESTORE
    cmp qword [run_exit], 0
    je run_finish
    lea rsi, [s_exit_code]
    call con_puts
    mov rax, [run_exit]
    call con_print_dec
    mov al, ']'
    call con_putc
    mov al, 10
    call con_putc
    jmp run_finish

run_crashed:                    ; CPU exception inside the program
    push qword [saved_flags]
    popfq
    RESTORE
    mov byte [want_gui], 0      ; the crash report stays in the terminal
    mov byte [defer_flush], 0
    cmp byte [ui_used], 0       ; a themed program: terminal back first, so
    je .term                    ; the message stays on screen
    mov byte [ui_used], 0
    mov byte [gfx_used], 0
    call draw_desktop
    call con_clear
.term:
    cmp dword [cur_col], 0
    je .crash_msg
    mov al, 10
    call con_putc
.crash_msg:
    lea rsi, [s_crashed]
    call con_puts
    call print_exception
    lea rsi, [s_crash_at]
    call con_puts
    mov rax, [exc_rip]
    sub rax, [prog_base]
    mov ecx, 8
    call con_print_hex
    lea rsi, [s_crash_end]
    call con_puts
    mov byte [defer_flush], 0   ; the program's memory is kept: other
    call free_loaded_files      ; processors (or devices) it started may
    jmp run_finish.freed        ; still be running in it

run_finish:
    mov byte [defer_flush], 0
    call free_loaded_files
    mov rcx, [prog_base]
    mov rdx, [prog_pages]
    mov rax, [bs]
    EFI [rax + BS_FREE_PAGES]
.freed:
    cmp byte [ui_used], 0
    jne .ui
    cmp byte [gfx_used], 0
    je .ret
    jmp wait_and_restore
.ui:
    mov byte [ui_used], 0       ; a themed program: straight back
    call draw_desktop
    jmp con_clear
.ret:
    ret

; ---- API for programs: all registers preserved except RAX ----
api_putc:                       ; RDI = character
    push rax
    mov eax, edi
    call con_putc
    pop rax
    ret

api_puts:                       ; RDI = zero-terminated string
    push rsi
    mov rsi, rdi
    call con_puts
    pop rsi
    ret

api_print_dec:                  ; RDI = unsigned number
    push rax
    mov rax, rdi
    call con_print_dec
    pop rax
    ret

api_print_hex:                  ; RDI = number (16 hex digits)
    push rax
    push rcx
    mov rax, rdi
    mov ecx, 16
    call con_print_hex
    pop rcx
    pop rax
    ret

api_getkey:                     ; -> RAX = key (waits)
    call kbd_getchar
    movzx eax, al
    ret

api_key:                        ; -> RAX = key, or 0 if none is waiting
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
.again:
    mov rcx, [conin]
    lea rdx, [key]
    EFI [rcx + CONIN_READKEY]
    test rax, rax
    jnz .none
    movzx eax, word [key + 2]
    cmp eax, 13
    jne .not_cr
    mov eax, 10
.not_cr:
    test eax, eax               ; a special key (arrows, ...): try again
    jz .again
    cmp eax, 126
    ja .again
    jmp .ret
.none:
    xor eax, eax
.ret:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    ret

api_color:                      ; RDI = 0xRRGGBB text colour
    mov [con_fg], edi
    ret

api_pixel:                      ; RDI = x, RSI = y, RDX = 0xRRGGBB
    SAVE
    cmp rdi, [fb_w]
    jae .done
    cmp rsi, [fb_h]
    jae .done
    mov byte [gfx_used], 1
    mov eax, edx
    call conv
    mov ecx, eax
    mov eax, edi
    mov ebx, esi
    call pixel_addr
    mov [rdi], ecx              ; back buffer
    cmp byte [have_back], 0
    je .done
    sub rdi, [back]             ; and straight to the screen
    add rdi, [fb_addr]
    mov [rdi], ecx
.done:
    RESTORE
    ret

api_rect:                       ; RDI = x, RSI = y, RDX = w, RCX = h, R8 = colour
    SAVE
    mov byte [gfx_used], 1
    mov r10, rdx
    mov r11, rcx
    mov eax, edi
    mov ebx, esi
    mov ecx, r10d
    mov edx, r11d
    mov esi, r8d
    call fill_rect
    RESTORE
    ret

api_clear_screen:               ; fill the whole screen with black
    SAVE
    mov byte [gfx_used], 1
    xor eax, eax
    xor ebx, ebx
    mov ecx, [fb_w]
    mov edx, [fb_h]
    xor esi, esi
    call fill_rect
    RESTORE
    ret

api_screen_size:                ; -> RAX = width, RDX = height
    mov rax, [fb_w]
    mov rdx, [fb_h]
    ret

api_sleep:                      ; RDI = milliseconds
    SAVE
    imul rcx, rdi, 1000         ; BS->Stall(microseconds)
    mov rax, [bs]
    EFI [rax + BS_STALL]
    RESTORE
    ret

api_exit:                       ; RDI = exit code; does not return
    mov rax, rdi
    jmp run_returned

api_clear_text:                 ; clear the terminal window
    jmp con_clear

api_system_table:               ; -> RAX = UEFI system table
    mov rax, [systab]
    ret

api_image_handle:               ; -> RAX = AsmOS's UEFI image handle
    mov rax, [image_handle]
    ret

api_desktop_next:               ; open the desktop when the program ends
    mov byte [want_gui], 1
    ret

%include "netboot.inc"

; After a program run from the terminal: the desktop if it asked for it
after_run:
    cmp byte [want_gui], 0
    je .r
    mov byte [want_gui], 0
    call cmd_gui
.r:
    ret

api_text_size:                  ; -> RAX = terminal columns, RDX = rows
    mov eax, [con_cols]
    mov edx, [con_rows]
    ret

; RDI = path (relative to the current folder) -> RAX = address of the whole
; file in memory, zero-terminated, RDX = size; RAX = 0 if it can't be loaded.
; The memory is freed automatically when the program ends.
LF_MAX equ 8
api_load_file:
    SAVE
    mov qword [lf_addr], 0
    mov qword [lf_size], 0
    cmp byte [mounted], 0
    je .done
    cmp dword [lf_count], LF_MAX
    jae .done
    mov rsi, rdi
    call make_path
    lea rsi, [path_buf]
    call resolve_path
    jc .done
    test dword [res_attr], 0x10
    jnz .done
    mov rax, [res_size]
    add rax, 4096               ; room for the terminating zero
    shr rax, 12
    mov r12, rax                ; pages
    xor ecx, ecx
    mov edx, 2                  ; EfiLoaderData
    mov r8, rax
    lea r9, [tmp_ptr]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jnz .done
    mov r13, [tmp_ptr]
    mov eax, [res_cluster]
    mov rdx, [res_size]
    call stream_start
    mov rdi, r13
.read:
    call stream_next
    jc .io
    test rcx, rcx
    jz .loaded
    mov rsi, [clus_buf]
    rep movsb
    jmp .read
.loaded:
    mov byte [rdi], 0
    mov eax, [lf_count]
    lea rdx, [lf_bases]
    mov [rdx + rax * 8], r13
    lea rdx, [lf_pages]
    mov [rdx + rax * 8], r12
    inc dword [lf_count]
    mov [lf_addr], r13
    mov rax, [res_size]
    mov [lf_size], rax
    jmp .done
.io:
    mov rcx, r13
    mov rdx, r12
    mov rax, [bs]
    EFI [rax + BS_FREE_PAGES]
.done:
    RESTORE
    mov rax, [lf_addr]
    mov rdx, [lf_size]
    ret

; RDI = bytes -> RAX = page-aligned memory below 4 GB for device DMA, or 0.
; Deliberately never freed: a device might still be writing to it after the
; program ends (for example if the program crashed mid-transfer).
api_alloc_dma:
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    mov eax, 0xFFFFFFFF         ; AllocateMaxAddress: highest allowed address
    mov [dma_addr], rax         ; (32-bit write zero-extends: below 4 GB)
    mov r8, rdi
    add r8, 4095
    shr r8, 12                  ; pages
    mov ecx, 1                  ; AllocateMaxAddress
    mov edx, 2                  ; EfiLoaderData
    lea r9, [dma_addr]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jz .ok
    mov qword [dma_addr], 0
.ok:
    mov rax, [dma_addr]
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    ret

; ---- themed user interface for programs (the desktop's look, Kaleidoscope
; schemes included). Drawing goes to the back buffer; UI_FLUSH shows it. A
; program that used these gets the terminal back without "press a key".

ui_begin:                       ; every drawing call starts with this
    mov byte [ui_used], 1
    mov byte [gfx_used], 1
    mov byte [defer_flush], 1
    ret

api_ui_desktop:                 ; the desktop background, whole screen
    SAVE
    call ui_begin
    call draw_plates
    RESTORE
    ret

; RDI = window: +0 x, +4 y, +8 w, +12 h (everything it covers, shadow
; included), +16 title (dq), +24 focus (dd, 1 = active). Draws the window and
; writes its content area to +28 x, +32 y, +36 w, +40 h.
api_ui_frame:
    SAVE
    call ui_begin
    call win_insets
    mov r12, rdi
    mov eax, [r12 + 8]          ; content width, at least 64
    sub eax, [win_il]
    sub eax, [win_ir]
    cmp eax, 64
    jge .w
    mov eax, 64
.w:
    mov [r12 + 36], eax
    mov eax, [r12 + 12]         ; content height, at least 32
    sub eax, [win_it]
    sub eax, [win_ib]
    cmp eax, 32
    jge .h
    mov eax, 32
.h:
    mov [r12 + 40], eax
    mov eax, [r12]              ; frame() places content at (x + 6, y + 30)
    add eax, [win_il]
    mov [r12 + 28], eax
    sub eax, 6
    mov ebx, [r12 + 4]
    add ebx, [win_it]
    mov [r12 + 32], ebx
    sub ebx, 30
    mov ecx, [r12 + 36]
    add ecx, 12
    mov edx, [r12 + 40]
    add edx, 38
    mov rsi, [r12 + 16]
    mov edi, [r12 + 24]
    call frame
    RESTORE
    ret

; RDI = y, RSI = height, RDX = 0 menu bar (top) / 1 status bar (bottom),
; across the whole screen -> RAX = a text colour that reads on it
api_ui_bar:
    SAVE
    call ui_begin
    mov ebx, edi
    mov r8d, edx
    mov edx, esi
    cmp byte [ks_on], 0
    je .builtin
    xor eax, eax
    mov ecx, [fb_w]
    call ks_bar
    mov eax, [ks_menu_text]
    test r8d, r8d
    jz .ret
    mov eax, [ks_status_text]
    jmp .ret
.builtin:
    mov ecx, 0xC87A40           ; copper pipe on top, steel below
    mov eax, 0x2A160A
    test r8d, r8d
    jz .pipe
    mov ecx, 0xA8A49C
    mov eax, 0x1E1A16
.pipe:
    push rax
    call pipe_rows
    pop rax
.ret:
    mov [ui_ret], eax
    RESTORE
    mov eax, [ui_ret]
    ret

; RDI = x, RSI = y, RDX = text, RCX = most characters, R8 = colour,
; R9 = background colour or -1 (none). 8x16 font.
api_ui_text:
    SAVE
    call ui_begin
    mov eax, edi
    mov ebx, esi
    mov esi, r8d
    mov ebp, r9d
    mov r10d, ecx
.l:
    test r10d, r10d
    jle .d
    mov cl, [rdx]
    test cl, cl
    jz .d
    call draw_char
    add eax, 8
    inc rdx
    dec r10d
    jmp .l
.d:
    RESTORE
    ret

; RDI = x, RSI = y, RDX = text, RCX = scale, R8 = colour: big block digits
; (the clock's font: 0-9 : . - and space)
api_ui_big:
    SAVE
    call ui_begin
    mov eax, edi
    mov ebx, esi
    mov r9, rcx
    mov esi, r8d
    mov ecx, r9d
    call text_big
    RESTORE
    ret

; RDI = x, RSI = y, RDX = w, RCX = h: copy that part of the back buffer to
; the screen
api_ui_flush:
    SAVE
    mov eax, edi
    mov ebx, esi
    mov r8, rcx
    mov ecx, edx
    mov edx, r8d
    call end_draw
    mov byte [defer_flush], 1   ; RECT and the rest keep drawing off screen
    RESTORE
    ret

; RDI = 64-byte buffer <- the look's colours: +0 text, +4 highlight, +8 dim,
; +12 program, +16 mark, +20 panel, +24 selection, +28 selection (inactive),
; +32 selected text, +36 separator, +40 track, +44 thumb, +48 thumb light,
; +52 big digits, +56 their shadow, +60 1 if a scheme is in use.
; -> RAX = 1 if a scheme is in use
api_ui_colors:
    push rcx
    push rsi
    push rdi
    lea rsi, [tc_first]
    mov ecx, 15
    rep movsd
    movzx eax, byte [ks_on]
    mov [rdi], eax
    pop rdi
    pop rsi
    pop rcx
    ret

; -> RAX = 0 if no key is waiting, else scan code << 16 | character
; (UEFI scan codes: 1-4 arrows, 5 Home, 6 End, 9 PgUp, 10 PgDn,
; 11-20 F1-F10, 23 Esc; Tab is character 9, Enter 13, Backspace 8)
api_key_full:
    call gui_readkey
    ret

; -> RAX = the scheme files on the stick (in /programs, /programs/schemes,
; /EFI/BOOT...), RDX = how many. Each entry is 320 bytes: +0 full path,
; +264 offset of the file name in the path (dd).
api_theme_list:
    SAVE
    mov qword [ui_ret], 0
    mov qword [ui_ret64], 0
    cmp byte [mounted], 0
    je .r
    call gui_init
    jc .r
    call gui_scan_programs
    mov eax, [g_nsch]
    mov [ui_ret64], rax
    mov rax, [g_schs]
    mov [ui_ret], rax
.r:
    RESTORE
    mov rax, [ui_ret]
    mov rdx, [ui_ret64]
    ret

; RDI = path of a scheme file (0 = AsmOS's built-in look), RSI = which
; scheme in the file (0 = first, -1 = the next one after the one in use)
; -> RAX = 0 and RDX = "Scheme: name (2 of 5)" on success, or RAX = error
; message
api_theme_apply:
    SAVE
    mov r13, rsi
    test rdi, rdi
    jnz .file
    call ks_reset
    lea rax, [s_ks_builtin_name]
    mov [ui_ret64], rax
    xor eax, eax
    jmp .ret
.file:
    cmp byte [mounted], 0
    je .fail
    mov rsi, rdi
    cmp r13d, -1
    je .cycle
    mov [ks_want], r13d
    call ks_apply_skip
    jmp .done
.cycle:
    call ks_cycle_path
.done:
    jc .ret
    call ks_make_msg
    lea rax, [ks_msg]
    mov [ui_ret64], rax
    xor eax, eax
    jmp .ret
.fail:
    lea rax, [s_ks_notfound_ui]
.ret:
    mov [ui_ret], rax
    RESTORE
    mov rax, [ui_ret]
    mov rdx, [ui_ret64]
    ret

; Free everything LOAD_FILE handed out
free_loaded_files:
    SAVE
.l:
    cmp dword [lf_count], 0
    je .done
    dec dword [lf_count]
    mov eax, [lf_count]
    lea rdx, [lf_bases]
    mov rcx, [rdx + rax * 8]
    lea rdx, [lf_pages]
    mov rdx, [rdx + rax * 8]
    mov rax, [bs]
    EFI [rax + BS_FREE_PAGES]
    jmp .l
.done:
    RESTORE
    ret

; Fill api_table with absolute addresses (the image can load anywhere).
api_init:
    push rax
    push rcx
    push rsi
    push rdi
    lea rsi, [api_rvas]
    lea rdi, [api_table]
.l:
    mov eax, [rsi]
    test eax, eax
    jz .done
    lea rcx, [img_base]
    add rax, rcx
    mov [rdi], rax
    add rsi, 4
    add rdi, 8
    jmp .l
.done:
    pop rdi
    pop rsi
    pop rcx
    pop rax
    ret

; =============================================================================
;  Live assembler: the "asm" prompt
;
;  Each line (one or more instructions separated by ';') is assembled into
;  x86-64 machine code by the encoder below, run immediately with the
;  prompt's own register set and stack, and the changed registers shown.
; =============================================================================
OP_TYPE  equ 0
OP_SIZE  equ 1                  ; 64 / 32 (register), or explicit memory size
OP_REG   equ 2
OP_BASE  equ 3                  ; 0xFF = none
OP_INDEX equ 4                  ; 0xFF = none
OP_SCALE equ 5                  ; log2
OP_VAL   equ 8                  ; immediate or displacement
T_REG    equ 1
T_MEM    equ 2
T_IMM    equ 3
T_CL     equ 4
ENC_MAX  equ 200
ASM_STACK_PAGES equ 4

%macro ASM_FAIL 1
    lea rax, [%1]
    mov [asm_err], rax
    stc
    ret
%endmacro

; One-time setup: executable page, private stack, IDT copy buffer
asm_init:
    cmp byte [asm_ready], 0
    jne .ok
    xor ecx, ecx
    mov edx, 1                  ; EfiLoaderCode: executable
    mov r8d, 1
    lea r9, [exec_page]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jnz .fail
    xor ecx, ecx
    mov edx, 2
    mov r8d, ASM_STACK_PAGES
    lea r9, [ustack_base]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jnz .fail
    mov rax, [ustack_base]      ; start 64 bytes below the end, so [rsp]
    add rax, ASM_STACK_PAGES * 4096 - 64  ; and [rsp+8].. stay in our memory
    mov [ustack_top], rax
    mov byte [asm_ready], 1
    call asm_reset
.ok:
    clc
    ret
.fail:
    stc
    ret

asm_reset:
    push rax
    push rcx
    push rdi
    lea rdi, [ureg]
    xor eax, eax
    mov ecx, 17
    rep stosq
    mov rdi, [ustack_base]      ; empty, zeroed stack
    mov ecx, ASM_STACK_PAGES * 512
    rep stosq
    mov rax, [ustack_top]
    mov [ureg + 4 * 8], rax
    mov qword [ureg + 16 * 8], 0x202
    pop rdi
    pop rcx
    pop rax
    ret

cmd_asm:
    cmp qword [idt_page], 0
    je .no_mem
    call asm_init
    jc .no_mem
    lea rsi, [s_asm_intro]
    call con_puts
.loop:
    lea rsi, [s_asm_prompt]
    mov eax, 0xC792EA
    call con_puts_color
    call read_line
    call asm_lowercase
    lea rsi, [line_buf]
.skip:
    cmp byte [rsi], ' '
    jne .skipped
    inc rsi
    jmp .skip
.skipped:
    cmp byte [rsi], 0
    je .loop
    lea rdx, [s_c_exit]
    call word_is
    je .ret
    lea rdx, [s_c_quit]
    call word_is
    je .ret
    lea rdx, [s_c_regs]
    call word_is
    je .regs
    lea rdx, [s_c_stack]
    call word_is
    je .stack
    lea rdx, [s_c_reset]
    call word_is
    je .reset
    lea rdx, [s_c_help]
    call word_is
    je .help
    mov byte [asm_dry], 0
    cmp byte [rsi], '?'         ; "?" in front: show the code, don't run it
    jne .run
    mov byte [asm_dry], 1
    mov byte [rsi], ' '
.run:
    call asm_line
    jmp .loop
.regs:
    call asm_show_regs
    jmp .loop
.stack:
    call asm_show_stack
    jmp .loop
.reset:
    call asm_reset
    lea rsi, [s_asm_reset]
    call con_puts
    jmp .loop
.help:
    lea rsi, [s_asm_help]
    call con_puts
    jmp .loop
.ret:
    ret
.no_mem:
    lea rsi, [s_no_mem]
    jmp con_puts

; ZF=1 if the line at RSI is exactly the word at RDX
word_is:
    push rax
    push rcx
    xor ecx, ecx
.l:
    mov al, [rdx + rcx]
    test al, al
    jz .end
    cmp al, [rsi + rcx]
    jne .ret
    inc ecx
    jmp .l
.end:
    cmp byte [rsi + rcx], 0
.ret:
    pop rcx
    pop rax
    ret

; Lower-case line_buf, except inside 'quotes'
asm_lowercase:
    push rax
    push rsi
    lea rsi, [line_buf]
    xor ah, ah                  ; inside quotes?
.l:
    mov al, [rsi]
    test al, al
    jz .done
    cmp al, "'"
    jne .not_quote
    xor ah, 1
.not_quote:
    test ah, ah
    jnz .next
    cmp al, 'A'
    jb .next
    cmp al, 'Z'
    ja .next
    add byte [rsi], 32
.next:
    inc rsi
    jmp .l
.done:
    pop rsi
    pop rax
    ret

; Assemble, run and report one input line
asm_line:
    SAVE
    mov dword [enc_len], 0
    lea rsi, [line_buf]
.stmt:
    call skip_spaces
    mov al, [rsi]
    test al, al
    jz .assembled
    cmp al, ';'
    jne .one
    inc rsi
    jmp .stmt
.one:
    call asm_statement
    jc .error
    cmp dword [enc_len], ENC_MAX
    jae .too_long
    jmp .stmt
.assembled:
    cmp dword [enc_len], 0
    je .done
%ifdef SERIAL_TEST
    call serial_bytes
%endif
    call asm_show_bytes
    cmp byte [asm_dry], 0
    jne .done
    mov rdi, [exec_page]        ; machine code, then  jmp [rip+0] ; dq return
    lea rsi, [enc_buf]
    mov ecx, [enc_len]
    rep movsb
    mov word [rdi], 0x25FF
    mov dword [rdi + 2], 0
    lea rax, [asm_exec_return]
    mov [rdi + 6], rax
    lea rsi, [ureg]             ; remember the registers before running
    lea rdi, [uprev]
    mov ecx, 17
    rep movsq
    call asm_exec
    jc .fault
    call asm_check_stack
%ifdef SERIAL_TEST
    call serial_regs
%endif
    call asm_show_changes
    jmp .done
.fault:
%ifdef SERIAL_TEST
    mov al, 'X'
    call serial_tag
    mov rax, [exc_vector]
    call serial_hex
    mov al, 10
    call serial_out
%endif
    lea rsi, [s_asm_fault]
    call con_puts
    call print_exception
    lea rsi, [s_asm_fault2]
    call con_puts
    jmp .done
.too_long:
    lea rax, [s_err_long]
    mov [asm_err], rax
.error:
%ifdef SERIAL_TEST
    mov al, 'E'
    call serial_tag
    mov al, 10
    call serial_out
%endif
    lea rsi, [s_asm_error]
    mov eax, 0xFF6B6B
    call con_puts_color
    mov rsi, [asm_err]
    call con_puts
    mov al, 10
    call con_putc
.done:
    RESTORE
    ret

%ifdef SERIAL_TEST
; Test builds only: report assembler results on COM1 for automated checks.
serial_out:                     ; AL
    push rax
    push rdx
    mov ah, al
    mov dx, 0x3FD
.wait:
    in al, dx
    test al, 0x20
    jz .wait
    mov dx, 0x3F8
    mov al, ah
    out dx, al
    pop rdx
    pop rax
    ret
serial_tag:                     ; "@@" + AL + " "
    push rax
    mov al, '@'
    call serial_out
    call serial_out
    pop rax
    call serial_out
    mov al, ' '
    jmp serial_out
serial_hex:                     ; RAX as 16 hex digits
    push rax
    push rbx
    push rcx
    push rdx
    mov rdx, rax
    lea rbx, [hex_digits]
    mov ecx, 16
.l:
    rol rdx, 4
    mov eax, edx
    and eax, 15
    mov al, [rbx + rax]
    call serial_out
    loop .l
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret
serial_bytes:                   ; "@@B 4801D8"
    SAVE
    mov al, 'B'
    call serial_tag
    lea rsi, [enc_buf]
    mov ecx, [enc_len]
    lea rbx, [hex_digits]
.l:
    movzx eax, byte [rsi]
    shr eax, 4
    mov al, [rbx + rax]
    call serial_out
    movzx eax, byte [rsi]
    and eax, 15
    mov al, [rbx + rax]
    call serial_out
    inc rsi
    loop .l
    mov al, 10
    call serial_out
    RESTORE
    ret
serial_regs:                    ; "@@R rax rcx ... r15 flags"
    SAVE
    mov al, 'R'
    call serial_tag
    xor ecx, ecx
    lea rsi, [ureg]
.l:
    mov rax, [rsi + rcx * 8]
    call serial_hex
    mov al, ' '
    call serial_out
    inc ecx
    cmp ecx, 17
    jb .l
    mov al, 10
    call serial_out
    RESTORE
    ret
%endif

skip_spaces:
    cmp byte [rsi], ' '
    jne .ret
    inc rsi
    jmp skip_spaces
.ret:
    ret

; Run the code in exec_page with the prompt's registers. CF=1 on a fault.
asm_exec:
    SAVE
    pushfq
    pop qword [saved_flags]
    mov [recover_rsp], rsp
    lea rax, [asm_exec_fault]
    mov [recover_rip], rax
    call exc_install
    mov [host_rsp], rsp
    mov rax, [ureg + 16 * 8]
    and eax, 0x8D5              ; arithmetic flags only; interrupts on
    or eax, 0x202
    mov rsp, [ureg + 4 * 8]
    push rax
    popfq
    mov rax, [ureg + 0 * 8]
    mov rcx, [ureg + 1 * 8]
    mov rdx, [ureg + 2 * 8]
    mov rbx, [ureg + 3 * 8]
    mov rbp, [ureg + 5 * 8]
    mov rsi, [ureg + 6 * 8]
    mov rdi, [ureg + 7 * 8]
    mov r8,  [ureg + 8 * 8]
    mov r9,  [ureg + 9 * 8]
    mov r10, [ureg + 10 * 8]
    mov r11, [ureg + 11 * 8]
    mov r12, [ureg + 12 * 8]
    mov r13, [ureg + 13 * 8]
    mov r14, [ureg + 14 * 8]
    mov r15, [ureg + 15 * 8]
    jmp [exec_page]
asm_exec_return:
    mov [ureg + 0 * 8], rax
    mov [ureg + 1 * 8], rcx
    mov [ureg + 2 * 8], rdx
    mov [ureg + 3 * 8], rbx
    mov [ureg + 4 * 8], rsp
    mov [ureg + 5 * 8], rbp
    mov [ureg + 6 * 8], rsi
    mov [ureg + 7 * 8], rdi
    mov [ureg + 8 * 8], r8
    mov [ureg + 9 * 8], r9
    mov [ureg + 10 * 8], r10
    mov [ureg + 11 * 8], r11
    mov [ureg + 12 * 8], r12
    mov [ureg + 13 * 8], r13
    mov [ureg + 14 * 8], r14
    mov [ureg + 15 * 8], r15
    pushfq
    pop qword [ureg + 16 * 8]
    mov rsp, [host_rsp]
    call exc_remove
    push qword [saved_flags]
    popfq
    RESTORE
    clc
    ret
asm_exec_fault:
    push qword [saved_flags]
    popfq
    RESTORE
    stc
    ret

; Keep the private stack pointer inside its pages
asm_check_stack:
    push rax
    push rdx
    mov rax, [ureg + 4 * 8]
    mov rdx, [ustack_base]
    add rdx, 256
    cmp rax, rdx
    jb .reset
    mov rdx, [ustack_top]
    cmp rax, rdx
    jbe .ok
.reset:
    mov rdx, [ustack_top]
    mov [ureg + 4 * 8], rdx
    push rsi
    lea rsi, [s_stack_reset]
    call con_puts
    pop rsi
.ok:
    pop rdx
    pop rax
    ret

; ---- statement parser ----

; RSI = statement text -> machine code appended to enc_buf. CF=1 on error.
asm_statement:
    mov qword [mnemonic], 0
    xor ecx, ecx
.mn:
    mov al, [rsi]
    call is_alnum
    jne .mn_end
    cmp ecx, 8
    jae .mn_skip
    lea rdx, [mnemonic]
    mov [rdx + rcx], al
.mn_skip:
    inc ecx
    inc rsi
    jmp .mn
.mn_end:
    test ecx, ecx
    jz .expected
    cmp ecx, 8
    ja .unknown
    mov rax, [mnemonic]         ; look the instruction up first
    lea rbx, [mn_table]
.find:
    mov rdx, [rbx]
    test rdx, rdx
    jz .unknown
    cmp rdx, rax
    je .found
    add rbx, 16
    jmp .find
.found:
    mov [mn_entry], rbx
    mov dword [nops], 0
.operand:
    call skip_spaces
    mov al, [rsi]
    test al, al
    jz .dispatch
    cmp al, ';'
    je .dispatch
    cmp dword [nops], 3
    jae .too_many
    mov eax, [nops]
    shl eax, 4
    lea rdi, [asm_ops]
    add rdi, rax
    call parse_operand
    jc .ret
    inc dword [nops]
    call skip_spaces
    mov al, [rsi]
    cmp al, ','
    jne .after
    inc rsi
    jmp .operand
.after:
    test al, al
    jz .dispatch
    cmp al, ';'
    je .dispatch
    ASM_FAIL s_err_syntax
.dispatch:
    mov rbx, [mn_entry]
    mov r12d, [rbx + 12]        ; parameter
    mov eax, [rbx + 8]
    lea rdx, [img_base]
    add rax, rdx
    lea r13, [asm_ops]
    lea r14, [asm_ops + 16]
    lea r15, [asm_ops + 32]
    push rsi
    call rax
    pop rsi
.ret:
    ret
.expected:
    ASM_FAIL s_err_expected
.unknown:
    mov rax, [mnemonic]         ; jumps, calls and returns get an explanation
    cmp al, 'j'
    je .flow
    cmp rax, 'call'
    je .flow
    cmp rax, 'ret'
    je .flow
    cmp rax, 'loop'
    je .flow
    ASM_FAIL s_err_unknown
.flow:
    ASM_FAIL s_err_flow
.too_many:
    ASM_FAIL s_err_ops

; AL -> ZF=1 if a-z or 0-9
is_alnum:
    cmp al, 'a'
    jb .digit
    cmp al, 'z'
    jbe .yes
    jmp .no
.digit:
    cmp al, '0'
    jb .no
    cmp al, '9'
    jbe .yes
.no:
    push rax
    or al, 1                    ; ZF=0 (AL != 0 after OR 1)
    pop rax
    ret
.yes:
    cmp al, al
    ret

; RSI -> RAX = up to 8 alphanumeric characters packed little-endian
; (0 if longer), RSI advanced past the word.
read_word:
    push rcx
    push rdx
    xor edx, edx
    xor ecx, ecx
.l:
    mov al, [rsi]
    call is_alnum
    jne .end
    cmp ecx, 8
    jae .skip
    push rcx
    shl ecx, 3
    movzx rax, al
    shl rax, cl
    or rdx, rax
    pop rcx
.skip:
    inc ecx
    inc rsi
    jmp .l
.end:
    mov rax, rdx
    cmp ecx, 8
    jbe .ret
    xor eax, eax
.ret:
    pop rdx
    pop rcx
    ret

; RAX = packed word -> CF=0, EDX = register number, ECX = size (64/32);
; or ECX = 8 for "cl". CF=1 if not a register.
lookup_reg:
    push rbx
    lea rbx, [reg64_names]
    xor edx, edx
.r64:
    cmp rax, [rbx + rdx * 8]
    je .is64
    inc edx
    cmp edx, 16
    jb .r64
    lea rbx, [reg32_names]
    xor edx, edx
.r32:
    cmp rax, [rbx + rdx * 8]
    je .is32
    inc edx
    cmp edx, 16
    jb .r32
    cmp rax, 'cl'
    je .is_cl
    pop rbx
    stc
    ret
.is64:
    mov ecx, 64
    jmp .ok
.is32:
    mov ecx, 32
    jmp .ok
.is_cl:
    mov edx, 1
    mov ecx, 8
.ok:
    pop rbx
    clc
    ret

; RSI = text -> RAX = number (decimal, 0x hex, 'c' character, optional '-')
parse_number:
    push rbx
    push rcx
    push rdx
    xor ebx, ebx                ; negative?
    cmp byte [rsi], '-'
    jne .sign_done
    inc ebx
    inc rsi
    call skip_spaces
.sign_done:
    xor eax, eax
    cmp byte [rsi], "'"
    je .char
    cmp byte [rsi], '0'
    jne .dec
    cmp byte [rsi + 1], 'x'
    jne .dec
    add rsi, 2
    xor ecx, ecx                ; digits seen
.hex:
    movzx edx, byte [rsi]
    sub edx, '0'
    cmp edx, 9
    jbe .hex_digit
    sub edx, 'a' - '0'
    cmp edx, 5
    ja .hex_end
    add edx, 10
.hex_digit:
    shl rax, 4
    or rax, rdx
    inc ecx
    inc rsi
    jmp .hex
.hex_end:
    test ecx, ecx
    jz .bad
    jmp .end
.dec:
    movzx edx, byte [rsi]
    sub edx, '0'
    cmp edx, 9
    ja .bad
.dec_loop:
    movzx edx, byte [rsi]
    sub edx, '0'
    cmp edx, 9
    ja .end
    imul rax, rax, 10
    add rax, rdx
    inc rsi
    jmp .dec_loop
.char:
    movzx eax, byte [rsi + 1]
    cmp byte [rsi + 2], "'"
    jne .bad
    add rsi, 3
.end:
    push rax
    mov al, [rsi]               ; "12abc" is not a number
    call is_alnum
    pop rax
    je .bad
    test ebx, ebx
    jz .ok
    neg rax
.ok:
    pop rdx
    pop rcx
    pop rbx
    clc
    ret
.bad:
    pop rdx
    pop rcx
    pop rbx
    ASM_FAIL s_err_number

; RSI = text, RDI = operand slot -> slot filled, RSI advanced. CF on error.
parse_operand:
    xor eax, eax
    mov [rdi], rax
    mov [rdi + 8], rax
    mov byte [rdi + OP_BASE], 0xFF
    mov byte [rdi + OP_INDEX], 0xFF
    call skip_spaces
    push rsi
    call read_word
    mov rdx, 'qword'
    cmp rax, rdx
    je .size64
    mov rdx, 'dword'
    cmp rax, rdx
    je .size32
    pop rsi                     ; not a size keyword: start again
    jmp .kind
.size64:
    add rsp, 8
    mov byte [rdi + OP_SIZE], 64
    jmp .ptr
.size32:
    add rsp, 8
    mov byte [rdi + OP_SIZE], 32
.ptr:
    call skip_spaces
    push rsi
    call read_word
    cmp rax, 'ptr'
    je .ptr_ok
    pop rsi
    jmp .need_mem
.ptr_ok:
    add rsp, 8
.need_mem:
    call skip_spaces
    cmp byte [rsi], '['
    jne .need_bracket
    jmp parse_mem
.kind:
    mov al, [rsi]
    cmp al, '['
    je parse_mem
    cmp al, 'a'
    jb .number
    cmp al, 'z'
    ja .number
    call read_word
    call lookup_reg
    jc .not_reg
    cmp ecx, 8
    je .cl
    mov byte [rdi + OP_TYPE], T_REG
    mov [rdi + OP_SIZE], cl
    mov [rdi + OP_REG], dl
    clc
    ret
.cl:
    mov byte [rdi + OP_TYPE], T_CL
    clc
    ret
.number:
    call parse_number
    jc .ret
    mov byte [rdi + OP_TYPE], T_IMM
    mov [rdi + OP_VAL], rax
    clc
.ret:
    ret
.not_reg:
    ASM_FAIL s_err_operand
.need_bracket:
    ASM_FAIL s_err_bracket

; RSI at '[' -> memory operand [base + index*scale + disp]
parse_mem:
    inc rsi
    mov byte [rdi + OP_TYPE], T_MEM
    xor r9d, r9d                ; displacement
    xor r10d, r10d              ; terms seen
.term:
    call skip_spaces
    cmp byte [rsi], ']'
    je .close
    xor r11d, r11d              ; sign: 0 = +, 1 = -
    test r10d, r10d
    jz .first
    mov al, [rsi]
    cmp al, '+'
    je .plus
    cmp al, '-'
    jne .syntax
    inc r11d
.plus:
    inc rsi
    call skip_spaces
.first:
    inc r10d
    mov al, [rsi]
    cmp al, 'a'
    jb .num
    cmp al, 'z'
    ja .num
    call read_word              ; a register
    call lookup_reg
    jc .bad_reg
    cmp ecx, 64
    jne .bad_reg
    test r11d, r11d
    jnz .syntax                 ; "- reg" is not allowed
    call skip_spaces
    cmp byte [rsi], '*'
    je .scaled
    cmp byte [rdi + OP_BASE], 0xFF
    jne .as_index
    mov [rdi + OP_BASE], dl
    jmp .term
.as_index:
    cmp byte [rdi + OP_INDEX], 0xFF
    jne .syntax
    mov [rdi + OP_INDEX], dl
    jmp .term
.scaled:
    inc rsi
    call skip_spaces
    push rdx
    call parse_number
    pop rdx
    jc .ret
    cmp byte [rdi + OP_INDEX], 0xFF
    jne .syntax
    mov [rdi + OP_INDEX], dl
    mov ecx, 0
    cmp rax, 1
    je .scale
    inc ecx
    cmp rax, 2
    je .scale
    inc ecx
    cmp rax, 4
    je .scale
    inc ecx
    cmp rax, 8
    jne .bad_scale
.scale:
    mov [rdi + OP_SCALE], cl
    jmp .term
.num:
    call parse_number
    jc .ret
    test r11d, r11d
    jz .add
    neg rax
.add:
    add r9, rax
    jmp .term
.close:
    test r10d, r10d
    jz .syntax
    inc rsi
    movsxd rax, r9d             ; displacement must fit 32 bits
    cmp rax, r9
    jne .range
    mov [rdi + OP_VAL], r9
    cmp byte [rdi + OP_INDEX], 4 ; [rax+rsp] -> [rsp+rax]
    jne .ok
    cmp byte [rdi + OP_SCALE], 0
    jne .ok
    mov al, [rdi + OP_BASE]
    cmp al, 4
    je .ok
    mov byte [rdi + OP_BASE], 4
    mov [rdi + OP_INDEX], al
.ok:
    clc
.ret:
    ret
.syntax:
    ASM_FAIL s_err_mem
.bad_reg:
    ASM_FAIL s_err_mem_reg
.bad_scale:
    ASM_FAIL s_err_scale
.range:
    ASM_FAIL s_err_range

; ---- encoder ----

emit_byte:                      ; AL
    push rdx
    push rbx
    mov edx, [enc_len]
    cmp edx, ENC_MAX
    jae .full
    lea rbx, [enc_buf]
    mov [rbx + rdx], al
.full:
    inc dword [enc_len]
    pop rbx
    pop rdx
    clc                         ; handlers tail-call this: report success
    ret

emit_imm32:                     ; EAX
    push rax
    push rcx
    mov ecx, 4
.l:
    call emit_byte
    shr eax, 8
    loop .l
    pop rcx
    pop rax
    clc
    ret

emit_imm64:                     ; RAX
    push rax
    push rcx
    mov ecx, 8
.l:
    call emit_byte
    shr rax, 8
    loop .l
    pop rcx
    pop rax
    clc
    ret

; Emit [REX] opcode ModRM [SIB] [disp] for an r/m operand.
; RDI = r/m operand, EDX = reg field (register or /digit), R8D = REX.W,
; ECX = opcode (two bytes if > 0xFF, high byte first). CF on error.
enc_rm:
    push rax
    push rbx
    mov eax, 0x40
    test r8d, r8d
    jz .w_done
    or eax, 8
.w_done:
    test edx, 8
    jz .r_done
    or eax, 4
.r_done:
    cmp byte [rdi + OP_TYPE], T_MEM
    je .mem_rex
    test byte [rdi + OP_REG], 8
    jz .rex
    or eax, 1
    jmp .rex
.mem_rex:
    movzx ebx, byte [rdi + OP_BASE]
    cmp ebx, 0xFF
    je .no_b
    test ebx, 8
    jz .no_b
    or eax, 1
.no_b:
    movzx ebx, byte [rdi + OP_INDEX]
    cmp ebx, 0xFF
    je .rex
    test ebx, 8
    jz .rex
    or eax, 2
.rex:
    cmp eax, 0x40
    je .opcode
    call emit_byte
.opcode:
    cmp ecx, 0xFF
    jbe .op1
    mov eax, ecx
    shr eax, 8
    call emit_byte
.op1:
    mov eax, ecx
    call emit_byte
    cmp byte [rdi + OP_TYPE], T_MEM
    je .mem
    mov eax, edx                ; register operand: mod = 11
    and eax, 7
    shl eax, 3
    or eax, 0xC0
    movzx ebx, byte [rdi + OP_REG]
    and ebx, 7
    or eax, ebx
    call emit_byte
    pop rbx
    pop rax
    clc
    ret
.mem:
    call enc_mem
    pop rbx
    pop rax
    ret

; ModRM/SIB/displacement for memory operand RDI with reg field EDX
enc_mem:
    push rax
    push rbx
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    movzx r9d, byte [rdi + OP_BASE]
    movzx r10d, byte [rdi + OP_INDEX]
    movzx r11d, byte [rdi + OP_SCALE]
    mov rcx, [rdi + OP_VAL]
    mov ebx, edx
    and ebx, 7
    shl ebx, 3
    cmp r10d, 4
    je .bad                     ; rsp cannot be an index register
    cmp r9d, 0xFF
    jne .base
    mov eax, ebx                ; no base: mod 00, SIB with base 101 + disp32
    or eax, 4
    call emit_byte
    mov eax, r11d
    shl eax, 6
    mov edx, 4
    cmp r10d, 0xFF
    je .nb_idx
    mov edx, r10d
    and edx, 7
.nb_idx:
    shl edx, 3
    or eax, edx
    or eax, 5
    call emit_byte
    jmp .disp32
.base:
    xor r8d, r8d                ; mod
    mov eax, r9d
    and eax, 7
    test rcx, rcx
    jnz .nonzero
    cmp eax, 5                  ; rbp/r13 always need a displacement
    jne .mod_done
    mov r8d, 1
    jmp .mod_done
.nonzero:
    movsx rax, cl
    cmp rax, rcx
    jne .d32
    mov r8d, 1
    jmp .mod_done
.d32:
    mov r8d, 2
.mod_done:
    mov eax, r8d
    shl eax, 6
    or eax, ebx
    cmp r10d, 0xFF
    jne .sib
    mov edx, r9d
    and edx, 7
    cmp edx, 4                  ; rsp/r12 as base need a SIB byte
    je .sib
    or eax, edx
    call emit_byte
    jmp .disp
.sib:
    or eax, 4
    call emit_byte
    mov eax, r11d
    shl eax, 6
    mov edx, 4
    cmp r10d, 0xFF
    je .sib_idx
    mov edx, r10d
    and edx, 7
.sib_idx:
    shl edx, 3
    or eax, edx
    mov edx, r9d
    and edx, 7
    or eax, edx
    call emit_byte
.disp:
    cmp r8d, 1
    jb .ok
    ja .disp32
    mov eax, ecx
    call emit_byte
    jmp .ok
.disp32:
    mov eax, ecx
    call emit_imm32
.ok:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rbx
    pop rax
    clc
    ret
.bad:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ASM_FAIL s_err_index

; R8D = 1 if operand RDI is 64-bit
op_w:
    xor r8d, r8d
    cmp byte [rdi + OP_SIZE], 64
    sete r8b
    ret

; Immediate in operand RDI checked for an operand of ECX bits (32/64):
; RAX = value (sign-extended). CF on overflow.
get_imm:
    push rdx
    mov rax, [rdi + OP_VAL]
    cmp ecx, 32
    je .s32
    movsxd rdx, eax
    cmp rdx, rax
    jne .range
    jmp .ok
.s32:
    mov rdx, rax
    sar rdx, 32
    jz .fits32
    cmp rdx, -1
    jne .range
    test eax, eax
    jns .range
.fits32:
    movsxd rax, eax
.ok:
    pop rdx
    clc
    ret
.range:
    pop rdx
    ASM_FAIL s_err_imm

; CF if the first operand is rsp (the prompt manages the stack pointer)
deny_rsp:
    cmp byte [r13 + OP_TYPE], T_REG
    jne .ok
    cmp byte [r13 + OP_REG], 4
    jne .ok
    ASM_FAIL s_err_rsp
.ok:
    clc
    ret

; Operand size of an r/m operand (register size, or explicit memory size)
; -> ECX = 32/64. CF if a memory operand has no size.
rm_size:
    movzx ecx, byte [rdi + OP_SIZE]
    test ecx, ecx
    jnz .ok
    ASM_FAIL s_err_size
.ok:
    clc
    ret

; Two-operand reg/mem forms: ECX = opcode for "r/m, reg", R9D = opcode for
; "reg, r/m"
binop_regmem:
    movzx eax, byte [r13 + OP_TYPE]
    movzx ebx, byte [r14 + OP_TYPE]
    cmp ebx, T_REG
    jne .b_not_reg
    cmp eax, T_MEM
    je .rm_reg_mem
    cmp eax, T_REG
    jne .bad
    mov al, [r13 + OP_SIZE]
    cmp al, [r14 + OP_SIZE]
    jne .mismatch
    jmp .rm_reg
.rm_reg_mem:
    mov al, [r13 + OP_SIZE]
    test al, al
    jz .rm_reg
    cmp al, [r14 + OP_SIZE]
    jne .mismatch
.rm_reg:
    mov rdi, r14
    call op_w
    mov rdi, r13
    movzx edx, byte [r14 + OP_REG]
    jmp enc_rm
.b_not_reg:
    cmp ebx, T_MEM
    jne .bad
    cmp eax, T_REG
    jne .bad
    mov al, [r14 + OP_SIZE]
    test al, al
    jz .reg_rm
    cmp al, [r13 + OP_SIZE]
    jne .mismatch
.reg_rm:
    mov rdi, r13
    call op_w
    mov rdi, r14
    movzx edx, byte [r13 + OP_REG]
    mov ecx, r9d
    jmp enc_rm
.bad:
    ASM_FAIL s_err_operands
.mismatch:
    ASM_FAIL s_err_mismatch

need2:
    cmp dword [nops], 2
    je .ok
    ASM_FAIL s_err_need2
.ok:
    clc
    ret

need1:
    cmp dword [nops], 1
    je .ok
    ASM_FAIL s_err_need1
.ok:
    clc
    ret

; ---- instruction handlers (R12D = table parameter) ----

h_alu:                          ; add or adc sbb and sub xor cmp  (R12 = 0..7)
    call need2
    jc .ret
    cmp r12d, 7                 ; cmp only reads its first operand
    je .allowed
    call deny_rsp
    jc .ret
.allowed:
    cmp byte [r14 + OP_TYPE], T_IMM
    je .imm
    mov ecx, r12d
    shl ecx, 3
    lea r9d, [ecx + 3]
    inc ecx
    jmp binop_regmem
.imm:
    mov rdi, r13
    cmp byte [rdi + OP_TYPE], T_IMM
    je .bad
    cmp byte [rdi + OP_TYPE], T_CL
    je .bad
    call rm_size
    jc .ret
    mov rdi, r14
    call get_imm
    jc .ret
    mov rbx, rax
    mov rdi, r13
    call op_w
    mov edx, r12d
    movsx rax, bl
    cmp rax, rbx
    jne .imm32
    mov ecx, 0x83
    call enc_rm
    jc .ret
    mov eax, ebx
    jmp emit_byte
.imm32:
    cmp byte [rdi + OP_TYPE], T_REG ; rax/eax: shorter 05+8n form
    jne .long
    cmp byte [rdi + OP_REG], 0
    jne .long
    test r8d, r8d
    jz .acc
    mov eax, 0x48
    call emit_byte
.acc:
    mov eax, r12d
    shl eax, 3
    add eax, 5
    call emit_byte
    mov eax, ebx
    jmp emit_imm32
.long:
    mov ecx, 0x81
    call enc_rm
    jc .ret
    mov eax, ebx
    call emit_imm32
    clc
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands

h_mov:
    call need2
    jc .ret
    call deny_rsp
    jc .ret
    cmp byte [r14 + OP_TYPE], T_IMM
    je .imm
    mov ecx, 0x89
    mov r9d, 0x8B
    jmp binop_regmem
.imm:
    mov rdi, r13
    cmp byte [rdi + OP_TYPE], T_REG
    je .reg_imm
    cmp byte [rdi + OP_TYPE], T_MEM
    jne .bad
    call rm_size
    jc .ret
    mov rdi, r14
    call get_imm
    jc .ret
    mov rbx, rax
    mov rdi, r13
    call op_w
    xor edx, edx
    mov ecx, 0xC7
    call enc_rm
    jc .ret
    mov eax, ebx
    call emit_imm32
    clc
    ret
.reg_imm:
    movzx edx, byte [rdi + OP_REG]
    cmp byte [rdi + OP_SIZE], 32
    je .reg32
    mov rax, [r14 + OP_VAL]
    mov rbx, rax
    shr rbx, 32
    jz .reg32                   ; fits in 32 unsigned bits: mov r32 zero-extends
    movsxd rbx, eax
    cmp rbx, rax
    jne .imm64
    mov r8d, 1                  ; fits 32 bits: C7 /0 (sign-extended)
    xor edx, edx
    mov ecx, 0xC7
    call enc_rm
    mov eax, ebx
    call emit_imm32
    clc
    ret
.imm64:
    mov rbx, rax                ; REX.W B8+r imm64
    mov eax, 0x48
    test edx, 8
    jz .rex64
    or eax, 1
.rex64:
    call emit_byte
    mov eax, edx
    and eax, 7
    add eax, 0xB8
    call emit_byte
    mov rax, rbx
    call emit_imm64
    clc
    ret
.reg32:
    mov ecx, 32
    mov rdi, r14
    call get_imm
    jc .ret
    mov rbx, rax
    test edx, 8
    jz .no_rex32
    mov eax, 0x41
    call emit_byte
.no_rex32:
    mov eax, edx
    and eax, 7
    add eax, 0xB8
    call emit_byte
    mov eax, ebx
    call emit_imm32
    clc
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands

h_test:
    call need2
    jc .ret
    cmp byte [r14 + OP_TYPE], T_IMM
    je .imm
    mov ecx, 0x85               ; 85 /r is symmetric: either order works
    mov r9d, 0x85
    jmp binop_regmem
.imm:
    mov rdi, r13
    cmp byte [rdi + OP_TYPE], T_REG
    je .imm_ok
    cmp byte [rdi + OP_TYPE], T_MEM
    jne .bad
.imm_ok:
    call rm_size
    jc .ret
    mov rdi, r14
    call get_imm
    jc .ret
    mov rbx, rax
    mov rdi, r13
    call op_w
    cmp byte [rdi + OP_TYPE], T_REG ; rax/eax: short A9 form
    jne .long
    cmp byte [rdi + OP_REG], 0
    jne .long
    test r8d, r8d
    jz .acc
    mov eax, 0x48
    call emit_byte
.acc:
    mov eax, 0xA9
    call emit_byte
    mov eax, ebx
    jmp emit_imm32
.long:
    xor edx, edx
    mov ecx, 0xF7
    call enc_rm
    jc .ret
    mov eax, ebx
    call emit_imm32
    clc
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands

h_xchg:
    call need2
    jc .ret
    call deny_rsp
    jc .ret
    cmp byte [r14 + OP_TYPE], T_REG
    jne .go
    cmp byte [r14 + OP_REG], 4
    je .rsp
    cmp byte [r13 + OP_TYPE], T_REG ; two registers: first one in the reg
    jne .go                         ; field, as NASM does
    xchg r13, r14
.go:
    mov ecx, 0x87
    mov r9d, 0x87
    jmp binop_regmem
.ret:
    ret
.rsp:
    ASM_FAIL s_err_rsp

h_lea:
    call need2
    jc .ret
    call deny_rsp
    jc .ret
    cmp byte [r13 + OP_TYPE], T_REG
    jne .bad
    cmp byte [r14 + OP_TYPE], T_MEM
    jne .bad
    mov rdi, r13
    call op_w
    mov rdi, r14
    movzx edx, byte [r13 + OP_REG]
    mov ecx, 0x8D
    jmp enc_rm
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands

h_imul:
    cmp dword [nops], 1
    jne .two
    mov r12d, 0x0500 | 0xF7     ; imul r/m: F7 /5
    jmp h_unary
.two:
    call deny_rsp
    jc .ret
    cmp byte [r13 + OP_TYPE], T_REG
    jne .bad
    mov al, [r14 + OP_TYPE]
    cmp al, T_REG
    je .src_ok
    cmp al, T_MEM
    jne .bad
.src_ok:
    cmp byte [r14 + OP_TYPE], T_REG
    jne .size_ok
    mov al, [r13 + OP_SIZE]
    cmp al, [r14 + OP_SIZE]
    jne .mismatch
.size_ok:
    mov rdi, r13
    call op_w
    mov rdi, r14
    movzx edx, byte [r13 + OP_REG]
    cmp dword [nops], 3
    je .three
    mov ecx, 0x0FAF             ; imul reg, r/m
    jmp enc_rm
.three:
    cmp byte [r15 + OP_TYPE], T_IMM
    jne .bad
    push rdi
    push rdx
    push r8
    movzx ecx, byte [r13 + OP_SIZE]
    mov rdi, r15
    call get_imm
    pop r8
    pop rdx
    pop rdi
    jc .ret
    mov rbx, rax
    movsx rax, bl
    cmp rax, rbx
    jne .imm32
    mov ecx, 0x6B
    call enc_rm
    jc .ret
    mov eax, ebx
    jmp emit_byte
.imm32:
    mov ecx, 0x69
    call enc_rm
    jc .ret
    mov eax, ebx
    call emit_imm32
    clc
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands
.mismatch:
    ASM_FAIL s_err_mismatch

h_unary:                        ; R12 = opcode | /digit << 8
    call need1
    jc .ret
    call deny_rsp
    jc .ret
    mov rdi, r13
    mov al, [rdi + OP_TYPE]
    cmp al, T_REG
    je .ok
    cmp al, T_MEM
    jne .bad
.ok:
    call rm_size
    jc .ret
    call op_w
    mov edx, r12d
    shr edx, 8
    movzx ecx, r12b
    jmp enc_rm
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands

h_shift:                        ; R12 = /digit
    call need2
    jc .ret
    call deny_rsp
    jc .ret
    mov rdi, r13
    mov al, [rdi + OP_TYPE]
    cmp al, T_REG
    je .ok
    cmp al, T_MEM
    jne .bad
.ok:
    call rm_size
    jc .ret
    call op_w
    mov edx, r12d
    cmp byte [r14 + OP_TYPE], T_CL
    je .by_cl
    cmp byte [r14 + OP_TYPE], T_IMM
    jne .bad
    mov rbx, [r14 + OP_VAL]
    cmp rbx, 63
    ja .range
    cmp rbx, 1
    je .by_one
    mov ecx, 0xC1
    call enc_rm
    jc .ret
    mov eax, ebx
    jmp emit_byte
.by_one:
    mov ecx, 0xD1
    jmp enc_rm
.by_cl:
    mov ecx, 0xD3
    jmp enc_rm
.ret:
    ret
.bad:
    ASM_FAIL s_err_shift
.range:
    ASM_FAIL s_err_imm

h_push:
    call need1
    jc .ret
    mov al, [r13 + OP_TYPE]
    cmp al, T_REG
    je .reg
    cmp al, T_IMM
    je .imm
    cmp al, T_MEM
    jne .bad
    mov rdi, r13                ; push qword [mem]: FF /6
    xor r8d, r8d
    mov edx, 6
    mov ecx, 0xFF
    jmp enc_rm
.reg:
    cmp byte [r13 + OP_SIZE], 64
    jne .need64
    movzx edx, byte [r13 + OP_REG]
    mov ebx, 0x50
    jmp push_pop_reg
.imm:
    mov rdi, r13
    mov ecx, 64
    call get_imm
    jc .ret
    mov rbx, rax
    movsx rax, bl
    cmp rax, rbx
    jne .imm32
    mov eax, 0x6A
    call emit_byte
    mov eax, ebx
    jmp emit_byte
.imm32:
    mov eax, 0x68
    call emit_byte
    mov eax, ebx
    call emit_imm32
    clc
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands
.need64:
    ASM_FAIL s_err_push64

h_pop:
    call need1
    jc .ret
    call deny_rsp
    jc .ret
    mov al, [r13 + OP_TYPE]
    cmp al, T_REG
    je .reg
    cmp al, T_MEM
    jne .bad
    mov rdi, r13                ; pop qword [mem]: 8F /0
    xor r8d, r8d
    xor edx, edx
    mov ecx, 0x8F
    jmp enc_rm
.reg:
    cmp byte [r13 + OP_SIZE], 64
    jne .need64
    movzx edx, byte [r13 + OP_REG]
    mov ebx, 0x58
    jmp push_pop_reg
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands
.need64:
    ASM_FAIL s_err_push64

push_pop_reg:                   ; EBX = 50/58, EDX = register
    test edx, 8
    jz .no_rex
    mov eax, 0x41
    call emit_byte
.no_rex:
    mov eax, edx
    and eax, 7
    add eax, ebx
    call emit_byte
    clc
    ret

h_bswap:
    call need1
    jc .ret
    call deny_rsp
    jc .ret
    cmp byte [r13 + OP_TYPE], T_REG
    jne .bad
    movzx edx, byte [r13 + OP_REG]
    mov eax, 0x40
    cmp byte [r13 + OP_SIZE], 64
    jne .w
    or eax, 8
.w:
    test edx, 8
    jz .b
    or eax, 1
.b:
    cmp eax, 0x40
    je .op
    call emit_byte
.op:
    mov eax, 0x0F
    call emit_byte
    mov eax, edx
    and eax, 7
    add eax, 0xC8
    call emit_byte
    clc
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands

h_bitscan:                      ; bsf / bsr reg, r/m  (R12 = BC / BD)
    call need2
    jc .ret
    call deny_rsp
    jc .ret
    cmp byte [r13 + OP_TYPE], T_REG
    jne .bad
    mov al, [r14 + OP_TYPE]
    cmp al, T_MEM
    je .ok
    cmp al, T_REG
    jne .bad
    mov al, [r13 + OP_SIZE]
    cmp al, [r14 + OP_SIZE]
    jne .bad
.ok:
    mov rdi, r13
    call op_w
    mov rdi, r14
    movzx edx, byte [r13 + OP_REG]
    mov ecx, 0x0F00
    or ecx, r12d
    jmp enc_rm
.ret:
    ret
.bad:
    ASM_FAIL s_err_operands

h_fixed:                        ; R12 = length | bytes << 8
    cmp dword [nops], 0
    jne .bad
    movzx ecx, r12b
    mov ebx, r12d
.l:
    shr ebx, 8
    mov eax, ebx
    call emit_byte
    dec ecx
    jnz .l
    clc
    ret
.bad:
    ASM_FAIL s_err_no_ops

; ---- output ----

; AL -> two hex digits
con_hex2:
    push rax
    push rbx
    push rcx
    lea rbx, [hex_digits]
    mov ecx, eax
    shr eax, 4
    and eax, 15
    mov al, [rbx + rax]
    call con_putc
    mov eax, ecx
    and eax, 15
    mov al, [rbx + rax]
    call con_putc
    pop rcx
    pop rbx
    pop rax
    ret

asm_show_bytes:
    SAVE
    push qword [con_fg]
    mov dword [con_fg], 0x7A8899
    lea rsi, [s_two_spaces]
    call con_puts
    lea rsi, [enc_buf]
    mov ecx, [enc_len]
.l:
    lodsb
    call con_hex2
    mov al, ' '
    call con_putc
    loop .l
    mov al, 10
    call con_putc
    pop qword [con_fg]
    RESTORE
    ret

; EDX = register number -> its name
print_reg_name:
    push rax
    push rsi
    lea rsi, [reg64_names]
    mov rax, [rsi + rdx * 8]
    mov [tmp_name], rax
    mov byte [tmp_name + 8], 0
    lea rsi, [tmp_name]
    call con_puts
    cmp edx, 8                  ; pad "r8"/"r9" to three characters
    je .pad
    cmp edx, 9
    jne .done
.pad:
    mov al, ' '
    call con_putc
.done:
    pop rsi
    pop rax
    ret

; RAX -> signed decimal
con_print_sdec:
    push rax
    test rax, rax
    jns .pos
    push rax
    mov al, '-'
    call con_putc
    pop rax
    neg rax
.pos:
    call con_print_dec
    pop rax
    ret

print_flags:
    SAVE
    lea rsi, [s_flags]
    call con_puts
    mov rbx, [ureg + 16 * 8]
    lea rsi, [flag_list]
.l:
    movzx ecx, byte [rsi]       ; bit number, then 2-letter name
    cmp ecx, 0xFF
    je .done
    mov al, [rsi + 1]
    call con_putc
    mov al, [rsi + 2]
    call con_putc
    mov al, '='
    call con_putc
    mov eax, '0'
    bt rbx, rcx
    adc eax, 0
    call con_putc
    mov al, ' '
    call con_putc
    add rsi, 3
    jmp .l
.done:
    mov al, 10
    call con_putc
    RESTORE
    ret

asm_show_changes:
    SAVE
    xor edx, edx
    xor ebx, ebx                ; any change?
.l:
    lea rsi, [ureg]
    mov rax, [rsi + rdx * 8]
    lea rsi, [uprev]
    cmp rax, [rsi + rdx * 8]
    je .next
    inc ebx
    lea rsi, [s_two_spaces]
    call con_puts
    push rax
    mov eax, 0x7FDBFF
    push qword [con_fg]
    mov [con_fg], eax
    call print_reg_name
    pop qword [con_fg]
    pop rax
    lea rsi, [s_equals]
    call con_puts
    mov ecx, 16
    call con_print_hex
    lea rsi, [s_paren]
    call con_puts
    call con_print_sdec
    mov al, ')'
    call con_putc
    mov al, 10
    call con_putc
.next:
    inc edx
    cmp edx, 16
    jb .l
    test ebx, ebx
    jnz .flags
    lea rsi, [s_no_change]
    call con_puts
.flags:
    call print_flags
    RESTORE
    ret

asm_show_regs:
    SAVE
    xor edx, edx
.l:
    lea rsi, [s_two_spaces]
    call con_puts
    call print_reg_name
    mov al, ' '
    call con_putc
    lea rsi, [ureg]
    mov rax, [rsi + rdx * 8]
    mov ecx, 16
    call con_print_hex
    inc edx
    test edx, 1
    jz .eol
    lea rsi, [s_two_spaces]
    call con_puts
    jmp .next
.eol:
    mov al, 10
    call con_putc
.next:
    cmp edx, 16
    jb .l
    call print_flags
    RESTORE
    ret

asm_show_stack:
    SAVE
    mov rsi, [ureg + 4 * 8]
    mov rdi, [ustack_top]
    cmp rsi, rdi
    jb .some
    lea rsi, [s_stack_empty]
    call con_puts
    jmp .done
.some:
    xor ebx, ebx                ; offset
.l:
    cmp rsi, rdi
    jae .done
    cmp ebx, 8 * 12
    jae .more
    push rsi
    lea rsi, [s_stack_line]
    call con_puts
    mov eax, ebx
    mov ecx, 2
    call con_print_hex
    lea rsi, [s_stack_mid]
    call con_puts
    pop rsi
    mov rax, [rsi]
    mov ecx, 16
    call con_print_hex
    mov al, 10
    call con_putc
    add rsi, 8
    add ebx, 8
    jmp .l
.more:
    lea rsi, [s_stack_more]
    call con_puts
.done:
    RESTORE
    ret

; One-time setup for user code: IDT copy buffer and the API table
exec_init:
    lea r9, [idt_page]
    call alloc_page
    jnc .ok
    mov qword [idt_page], 0
.ok:
    call api_init
    ret

; =============================================================================
;  Desktop ("gui"): file manager, clock and program launcher
;
;  Look: an original industrial theme - riveted steel plates, copper pipes,
;  a brass pressure-gauge clock and green indicator lamps - inspired by the
;  Kaleidoscope scheme "BoilerPlate" by timechanic industries (1998, Mac OS
;  7-9; see https://macthemes.garden/themes/95a85cd284c4-BoilerPlate).
;  None of their artwork is copied: everything here is drawn by code.
;
;  Keys: Tab switches panel, arrows / PgUp / PgDn / Home / End move,
;  Enter opens a folder, views a file or runs a program, Backspace goes up,
;  A runs a program with arguments, D rescans disks, F5 refreshes,
;  Esc goes back to the terminal. A mouse works too when the firmware
;  offers one (UEFI Simple Pointer): click selects, click again opens.
; =============================================================================
G_MAX       equ 1024            ; entries shown per folder
G_ENT       equ 272             ; name[256], attributes @256, size @264
G_PMAX      equ 160             ; launcher entries: programs and schemes
G_PENT      equ 320             ; path[256], size @256, name offset @264, kind @268
G_PKIND     equ 268
PK_PROG     equ 0               ; kinds of launcher entry
PK_SCHEME   equ 1               ; a file with Kaleidoscope schemes in it
PK_BUILTIN  equ 2               ; the built-in look
G_BUF_SIZE  equ G_MAX * G_ENT + G_MAX * 4 + 2 * G_PMAX * G_PENT
G_VIEW_MAX  equ 256 * 1024      ; the viewer shows the first 256 KB
G_ROW       equ 20              ; file list row height
G_PROW      equ 36              ; program list row height
TOPBAR_H    equ 32
G_GAP       equ 10              ; clear space between windows
BOTBAR_H    equ 28
G_MARGIN    equ 16
CUR_W       equ 11
CUR_H       equ 18

SC_UP       equ 1               ; UEFI scan codes
SC_DOWN     equ 2
SC_RIGHT    equ 3
SC_LEFT     equ 4
SC_HOME     equ 5
SC_END      equ 6
SC_PGUP     equ 9
SC_PGDN     equ 10
SC_F5       equ 0x0F
SC_ESC      equ 0x17

C_TEXT      equ 0xE8D8B8        ; parchment
C_BRASS     equ 0xF2C66D
C_DIM       equ 0x9A8C78
C_PROG      equ 0x9CF08A
C_GREEN     equ 0x7CFF6B
C_IRON      equ 0x2B2622
C_PANEL     equ 0x15120F
C_SEL       equ 0x2E5A22        ; selection, focused panel
C_SEL_OFF   equ 0x3A322A        ; selection, other panel

KS_LIST_MAX     equ 32          ; pieces per window side in a scheme
KS_TBAR_MAX     equ 40          ; tallest title bar for older schemes
KS_NIMGS        equ 10          ; images kept for the current scheme
KS_DESK_DEFAULT equ 0x6B7BA5    ; desktop when a scheme has no pattern

cmd_gui:
    call gui_init
    jc .nomem
    mov byte [defer_flush], 0
    call gui_layout
    call gui_scan_programs
    call gui_load_dir
    mov byte [g_view], 0
    mov byte [g_quit], 0
    mov qword [g_msg], 0
.full:
    mov byte [g_redraw], 0
    call gui_draw_all
.loop:
    cmp byte [g_quit], 0
    jne .exit
    call gui_tick
    call gui_mouse
    call gui_readkey
    test eax, eax
    jz .idle
    call gui_key
    jmp .redraw
.idle:
    cmp byte [g_redraw], 0
    jne .redraw
    mov ecx, 15000              ; 15 ms
    mov rax, [bs]
    EFI [rax + BS_STALL]
    jmp .loop
.redraw:
    movzx eax, byte [g_redraw]
    cmp eax, 2
    jae .full
    mov byte [g_redraw], 0
    test eax, eax
    jz .loop
    call gui_draw_panels
    call cursor_draw
    jmp .loop
.exit:
    mov byte [defer_flush], 0
    call draw_desktop
    call con_clear
    ret
.nomem:
    lea rsi, [s_g_nomem]
    jmp con_puts

; One-time setup: list buffers, viewer buffer, the mouse. CF=1 if no memory.
gui_init:
    cmp qword [g_buf], 0
    jne .view
    xor ecx, ecx
    mov edx, 2
    mov r8d, (G_BUF_SIZE + 4095) / 4096
    lea r9, [g_buf]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jz .got
    mov qword [g_buf], 0
    stc
    ret
.got:
    mov rax, [g_buf]
    add rax, G_MAX * G_ENT
    mov [g_order], rax
    add rax, G_MAX * 4
    mov [g_progs], rax
    add rax, G_PMAX * G_PENT
    mov [g_schs], rax
.view:
    cmp qword [g_vbuf], 0       ; no viewer buffer is not fatal
    jne .ptr
    xor ecx, ecx
    mov edx, 2
    mov r8d, G_VIEW_MAX / 4096
    lea r9, [g_vbuf]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jz .ptr
    mov qword [g_vbuf], 0
.ptr:
    cmp byte [g_ptr_tried], 0
    jne .ok
    mov byte [g_ptr_tried], 1
    mov qword [g_ptr], 0
    cmp byte [have_back], 0     ; the cursor is erased from the back buffer
    je .ok
    lea rcx, [ptr_guid]
    xor edx, edx
    lea r8, [tmp_ptr]
    mov rax, [bs]
    EFI [rax + BS_LOCATE_PROT]
    test rax, rax
    jnz .ok
    mov rcx, [tmp_ptr]
    test rcx, rcx
    jz .ok
    mov [g_ptr], rcx
    xor edx, edx                ; Reset(this, FALSE)
    EFI [rcx]
    mov eax, [fb_w]
    shr eax, 1
    mov [g_mx], eax
    mov eax, [fb_h]
    shr eax, 1
    mov [g_my], eax
.ok:
    clc
    ret

; RSI = x, y, w, h: copy that part of the back buffer to the screen
end_draw_rect:
    push rax
    push rbx
    push rcx
    push rdx
    mov eax, [rsi]
    mov ebx, [rsi + 4]
    mov ecx, [rsi + 8]
    mov edx, [rsi + 12]
    call end_draw
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; Window and list geometry from the screen size
gui_layout:
    SAVE
    call win_insets
    ; outer rectangles (everything a window draws, shadow included):
    ; files on the left 55 %, clock above programs on the right,
    ; G_GAP between windows, G_MARGIN to the screen edges and bars
    mov r8d, [fb_w]             ; usable width and height
    sub r8d, 2 * G_MARGIN
    mov r9d, [fb_h]
    sub r9d, TOPBAR_H + BOTBAR_H + 2 * G_MARGIN
    lea eax, [r8d - G_GAP]
    imul eax, 55
    xor edx, edx
    mov ecx, 100
    div ecx
    lea rdi, [g_fo]             ; files
    mov dword [rdi], G_MARGIN
    mov dword [rdi + 4], TOPBAR_H + G_MARGIN
    mov [rdi + 8], eax
    mov [rdi + 12], r9d
    lea r10d, [eax + G_MARGIN + G_GAP]  ; right column x
    mov r11d, r8d
    add r11d, G_MARGIN
    sub r11d, r10d              ; and width
    lea eax, [r9d - G_GAP]
    imul eax, 45
    xor edx, edx
    mov ecx, 100
    div ecx
    lea rdi, [g_co]             ; clock
    mov [rdi], r10d
    mov dword [rdi + 4], TOPBAR_H + G_MARGIN
    mov [rdi + 8], r11d
    mov [rdi + 12], eax
    lea rdi, [g_po]             ; programs
    mov [rdi], r10d
    lea edx, [eax + TOPBAR_H + G_MARGIN + G_GAP]
    mov [rdi + 4], edx
    mov [rdi + 8], r11d
    sub r9d, eax
    sub r9d, G_GAP
    mov [rdi + 12], r9d
    ; frame arguments from them: the content area is the outer rectangle
    ; less the look's borders, and frame() puts it at (x + 6, y + 30)
    lea rsi, [g_fo]
    lea rdi, [g_fx]
    call .frame_args
    lea rsi, [g_co]
    lea rdi, [g_cx]
    call .frame_args
    lea rsi, [g_po]
    lea rdi, [g_px]
    call .frame_args

    mov eax, [g_fx]             ; file list
    add eax, 12
    mov [g_flx], eax
    mov eax, [g_fy]
    add eax, 62
    mov [g_fly], eax
    mov eax, [g_fw]
    sub eax, 36
    mov [g_flw], eax
    mov eax, [g_fh]
    sub eax, 72
    xor edx, edx
    mov ecx, G_ROW
    div ecx
    call .at_least_1
    mov [g_flrows], eax
    mov eax, [g_fh]             ; viewer
    sub eax, 70
    shr eax, 4
    call .at_least_1
    mov [g_vrows], eax
    mov eax, [g_fw]
    sub eax, 28
    shr eax, 3
    mov [g_vcols], eax
    mov eax, [g_px]             ; program list
    add eax, 12
    mov [g_plx], eax
    mov eax, [g_py]
    add eax, 36
    mov [g_ply], eax
    mov eax, [g_pw]
    sub eax, 36
    mov [g_plw], eax
    mov eax, [g_ph]
    sub eax, 46
    xor edx, edx
    mov ecx, G_PROW
    div ecx
    call .at_least_1
    mov [g_plrows], eax
    RESTORE
    ret
.at_least_1:
    test eax, eax
    jg .r
    mov eax, 1
.r:
    ret
; RSI = outer x, y, w, h -> RDI = frame x, y, w, h
.frame_args:
    mov eax, [rsi]
    add eax, [win_il]
    sub eax, 6
    mov [rdi], eax
    mov eax, [rsi + 4]
    add eax, [win_it]
    sub eax, 30
    mov [rdi + 4], eax
    mov eax, [rsi + 8]          ; content width, at least 64
    sub eax, [win_il]
    sub eax, [win_ir]
    cmp eax, 64
    jge .fw
    mov eax, 64
.fw:
    add eax, 12
    mov [rdi + 8], eax
    mov eax, [rsi + 12]         ; content height, at least 64
    sub eax, [win_it]
    sub eax, [win_ib]
    cmp eax, 64
    jge .fh
    mov eax, 64
.fh:
    add eax, 38
    mov [rdi + 12], eax
    ret

; RAX = image: ks_marg (left, top, right, bottom) = how many columns and
; rows at each edge are fully transparent. Called for the second picture,
; it keeps the smaller margins of the two. (First call: set ks_marg_first.)
ks_clear_margins:
    test rax, rax
    jz .ret
    SAVE
    mov r8d, [rax]              ; w
    mov r9d, [rax + 4]          ; h
    lea r10, [rax + 8]
    mov r11d, r8d               ; opaque bounds: x0, y0, x1, y1
    mov r12d, r9d
    mov r13d, -1
    mov r14d, -1
    xor ebx, ebx                ; y
.y:
    cmp ebx, r9d
    jae .done
    xor ecx, ecx                ; x
.x:
    cmp ecx, r8d
    jae .ny
    test dword [r10], 0xFF000000
    jz .nx
    cmp ecx, r11d
    jge .a
    mov r11d, ecx
.a:
    cmp ebx, r12d
    jge .b
    mov r12d, ebx
.b:
    cmp ecx, r13d
    jle .c
    mov r13d, ecx
.c:
    mov r14d, ebx
.nx:
    add r10, 4
    inc ecx
    jmp .x
.ny:
    inc ebx
    jmp .y
.done:
    test r13d, r13d
    js .out                     ; nothing opaque: no margins
    mov eax, r11d               ; margins of this picture
    mov ebx, r12d
    mov ecx, r8d
    sub ecx, r13d
    dec ecx
    mov edx, r9d
    sub edx, r14d
    dec edx
    cmp byte [ks_marg_first], 0
    jne .set
    cmp eax, [ks_marg]
    jae .k1
    mov [ks_marg], eax
.k1:
    cmp ebx, [ks_marg + 4]
    jae .k2
    mov [ks_marg + 4], ebx
.k2:
    cmp ecx, [ks_marg + 8]
    jae .k3
    mov [ks_marg + 8], ecx
.k3:
    cmp edx, [ks_marg + 12]
    jae .out
    mov [ks_marg + 12], edx
    jmp .out
.set:
    mov [ks_marg], eax
    mov [ks_marg + 4], ebx
    mov [ks_marg + 8], ecx
    mov [ks_marg + 12], edx
    mov byte [ks_marg_first], 0
.out:
    RESTORE
.ret:
    ret

; How far each window reaches past its content area, on each side, in the
; look in use: win_il, win_it, win_ir, win_ib
win_insets:
    push rax
    push rcx
    cmp byte [ks_on], 0
    jne .scheme
    mov dword [win_il], 6       ; built-in: frame() plus its 6-pixel shadow
    mov dword [win_it], 30
    mov dword [win_ir], 6 + 6
    mov dword [win_ib], 8 + 6
    jmp .r
.scheme:
    cmp dword [ks_kind], 1
    jne .old
    mov rcx, [ks_win_a]         ; Kaleidoscope 2: the window picture around
    mov eax, [ks_ct_l]          ; its content rectangle...
    mov [win_il], eax
    mov eax, [ks_ct_t]
    mov [win_it], eax
    mov eax, [rcx]
    sub eax, [ks_ct_r]
    mov [win_ir], eax
    mov eax, [rcx + 4]
    sub eax, [ks_ct_b]
    mov [win_ib], eax
    push rdx                    ; ...less margins that are see-through in
    push rsi                    ; both the active and the inactive picture
    push rdi
    mov dword [ks_marg], 0
    mov dword [ks_marg + 4], 0
    mov dword [ks_marg + 8], 0
    mov dword [ks_marg + 12], 0
    mov byte [ks_marg_first], 1
    mov rax, [ks_win_a]
    call ks_clear_margins
    mov rax, [ks_win_i]
    call ks_clear_margins
    lea rsi, [ks_marg]
    lea rdi, [win_il]
    mov ecx, 4
.m:
    mov eax, [rdi]
    sub eax, [rsi]
    jns .m_ok
    xor eax, eax
.m_ok:
    mov [rdi], eax
    add rsi, 4
    add rdi, 4
    loop .m
    pop rdi
    pop rsi
    pop rdx
    jmp .r
.old:
    call ks_old_tbar            ; older schemes: outline + title bar
    add eax, 2
    mov [win_it], eax
    mov dword [win_il], 2
    mov dword [win_ir], 2
    mov dword [win_ib], 2
.r:
    pop rcx
    pop rax
    ret

; ---- drawing helpers ---------------------------------------------------------

begin_draw:
    mov byte [defer_flush], 1
    ret

; EAX, EBX, ECX, EDX = rectangle: stop deferring and copy it to the screen
end_draw:
    SAVE
    mov byte [defer_flush], 0
    cmp eax, [fb_w]
    jae .done
    cmp ebx, [fb_h]
    jae .done
    mov esi, eax
    add esi, ecx
    cmp esi, [fb_w]
    jbe .w
    mov ecx, [fb_w]
    sub ecx, eax
.w:
    mov esi, ebx
    add esi, edx
    cmp esi, [fb_h]
    jbe .h
    mov edx, [fb_h]
    sub edx, ebx
.h:
    test ecx, ecx
    jz .done
    test edx, edx
    jz .done
    call flush_rect
.done:
    RESTORE
    ret

; EAX = 0xRRGGBB, ECX = factor 0..255 -> EAX darkened
shade:
    push rbx
    push rdx
    push rsi
    mov esi, eax
    mov eax, esi
    shr eax, 16
    and eax, 0xFF
    imul eax, ecx
    shr eax, 8
    shl eax, 16
    mov ebx, eax
    mov eax, esi
    shr eax, 8
    and eax, 0xFF
    imul eax, ecx
    shr eax, 8
    shl eax, 8
    or ebx, eax
    mov eax, esi
    and eax, 0xFF
    imul eax, ecx
    shr eax, 8
    or eax, ebx
    pop rsi
    pop rdx
    pop rbx
    ret

; ESI = colour 1, EDI = colour 2, EAX = t 0..256 -> EAX between them
lerp:
    push rbx
    push rcx
    push rdx
    push r8
    mov r8d, eax
    xor ebx, ebx
    mov ecx, 16
.ch:
    mov eax, esi
    shr eax, cl
    and eax, 0xFF
    mov edx, edi
    shr edx, cl
    and edx, 0xFF
    sub edx, eax
    imul edx, r8d
    sar edx, 8
    add eax, edx
    and eax, 0xFF
    shl eax, cl
    or ebx, eax
    sub ecx, 8
    jns .ch
    mov eax, ebx
    pop r8
    pop rdx
    pop rcx
    pop rbx
    ret

; EAX x, EBX y, ECX w, EDX h, ESI top colour, EDI bottom colour
vgrad:
    SAVE
    mov r12d, edx
    mov r13d, eax
    mov r14d, ecx
    xor r15d, r15d
.row:
    cmp r15d, r12d
    jae .done
    mov eax, r15d
    shl eax, 8
    xor edx, edx
    mov ecx, r12d
    div ecx
    call lerp
    push rsi
    mov esi, eax
    mov eax, r13d
    mov ecx, r14d
    mov edx, 1
    call fill_rect
    pop rsi
    inc ebx
    inc r15d
    jmp .row
.done:
    RESTORE
    ret

; EAX x, EBX y, ECX w, EDX h, ESI light (top/left), EDI dark, R8D thickness
bevel:
    SAVE
    mov r9d, ecx
    mov r10d, edx
    mov edx, r8d                ; top
    call fill_rect
    mov ecx, r8d                ; left
    mov edx, r10d
    call fill_rect
    mov esi, edi
    mov ecx, r9d                ; bottom
    mov edx, r8d
    push rbx
    add ebx, r10d
    sub ebx, r8d
    call fill_rect
    pop rbx
    add eax, r9d                ; right
    sub eax, r8d
    mov ecx, r8d
    mov edx, r10d
    call fill_rect
    RESTORE
    ret

; EAX = n -> EAX = floor(sqrt(n))
isqrt:
    push rbx
    push rcx
    push rdx
    mov ecx, eax
    xor eax, eax
    mov ebx, 1 << 30
.top:
    cmp ebx, ecx
    jbe .loop
    shr ebx, 2
    jnz .top
.loop:
    test ebx, ebx
    jz .done
    lea edx, [eax + ebx]
    cmp ecx, edx
    jb .skip
    sub ecx, edx
    shr eax, 1
    add eax, ebx
    jmp .next
.skip:
    shr eax, 1
.next:
    shr ebx, 2
    jmp .loop
.done:
    pop rdx
    pop rcx
    pop rbx
    ret

; EAX = centre x, EBX = centre y, ECX = radius, ESI = colour
disc:
    SAVE
    mov r8d, eax
    mov r9d, ebx
    mov r10d, ecx
    mov r11d, ecx
    neg r11d                    ; dy
.row:
    cmp r11d, r10d
    jg .done
    mov eax, r10d
    imul eax, eax
    mov edx, r11d
    imul edx, edx
    sub eax, edx
    call isqrt
    mov ecx, eax
    lea ecx, [ecx * 2 + 1]
    mov edx, r8d
    sub edx, eax
    mov eax, edx
    lea ebx, [r9d + r11d]
    mov edx, 1
    call fill_rect
    inc r11d
    jmp .row
.done:
    RESTORE
    ret

; EAX, EBX = centre of a rivet
rivet:
    SAVE
    mov ecx, 3
    inc eax
    inc ebx
    mov esi, 0x120F0C
    call disc
    dec eax
    dec ebx
    mov esi, 0x7A7066
    call disc
    dec eax
    dec ebx
    mov ecx, 1
    mov esi, 0xCFC5B8
    call disc
    RESTORE
    ret

; EAX, EBX = centre, ESI = 0 off / 1 on
lamp:
    SAVE
    mov edi, esi
    mov ecx, 6
    mov esi, 0x0A0806
    call disc
    mov ecx, 5
    mov esi, 0x1A2E18
    test edi, edi
    jz .off
    mov esi, 0x2FB82A
    call disc
    mov ecx, 3
    mov esi, 0x8CFF7A
    call disc
    dec eax
    dec ebx
    mov ecx, 1
    mov esi, 0xEAFFE2
    call disc
    jmp .done
.off:
    call disc
    mov ecx, 2
    mov esi, 0x284A24
    call disc
.done:
    RESTORE
    ret

; RDX = string -> ECX = length
g_strlen:
    xor ecx, ecx
.l:
    cmp byte [rdx + rcx], 0
    je .d
    inc ecx
    jmp .l
.d:
    ret

; EAX x, EBX y, RDX string, ESI colour, ECX = most characters (transparent)
text_n:
    SAVE
    mov ebp, -1
    mov r8d, ecx
.l:
    test r8d, r8d
    jle .d
    mov cl, [rdx]
    test cl, cl
    jz .d
    call draw_char
    add eax, 8
    inc rdx
    dec r8d
    jmp .l
.d:
    RESTORE
    ret

; Same with a dark drop shadow (none on a scheme's panels)
text_sh:
    cmp byte [ks_on], 0
    jne text_n
    SAVE
    mov edi, esi
    inc eax
    inc ebx
    mov esi, 0x050403
    call text_n
    dec eax
    dec ebx
    mov esi, edi
    call text_n
    RESTORE
    ret

; Engraved text on light metal: ESI = dark colour, EDI = highlight
text_eng:
    SAVE
    xchg esi, edi
    inc ebx
    call text_n
    dec ebx
    xchg esi, edi
    call text_n
    RESTORE
    ret

; EAX x, EBX y, RDX string, ESI colour, ECX scale: big pixel font
text_big:
    SAVE
    mov r8d, eax
    mov r9d, ebx
    mov r10d, ecx
    mov r15, rdx                ; (RDX is fill_rect's height below)
.ch:
    movzx eax, byte [r15]
    test eax, eax
    jz .done
    sub eax, 32
    cmp eax, 95
    jb .ok
    mov eax, '?' - 32
.ok:
    shl eax, 4
    lea r11, [font]
    add r11, rax
    xor r12d, r12d
.row:
    cmp r12d, 16
    jae .next_ch
    mov r13b, [r11 + r12]
    xor r14d, r14d
.col:
    cmp r14d, 8
    jae .next_row
    test r13b, 0x80
    jz .skip
    mov eax, r14d
    imul eax, r10d
    add eax, r8d
    mov ebx, r12d
    imul ebx, r10d
    add ebx, r9d
    mov ecx, r10d
    mov edx, r10d
    call fill_rect
.skip:
    shl r13b, 1
    inc r14d
    jmp .col
.next_row:
    inc r12d
    jmp .row
.next_ch:
    mov eax, r10d
    shl eax, 3
    add r8d, eax
    inc r15
    jmp .ch
.done:
    RESTORE
    ret

; EAX x, EBX y, ECX kind: 0 folder, 1 file, 2 program, 3 parent folder
icon:
    SAVE
    mov r8d, eax
    mov r9d, ebx
    cmp ecx, 1
    je .file
    cmp ecx, 2
    je .prog
    cmp ecx, 3
    je .up
    lea eax, [r8d + 1]          ; folder: brass box with a tab
    lea ebx, [r9d + 2]
    mov ecx, 6
    mov edx, 3
    mov esi, 0xB8892E
    call fill_rect
    lea ebx, [r9d + 4]
    mov ecx, 14
    mov edx, 10
    mov esi, 0xD9A440
    call fill_rect
    lea eax, [r8d + 2]
    lea ebx, [r9d + 5]
    mov ecx, 12
    mov edx, 1
    mov esi, 0xF2CC7A
    call fill_rect
    lea eax, [r8d + 1]
    lea ebx, [r9d + 13]
    mov ecx, 14
    mov esi, 0x7A5418
    call fill_rect
    jmp .done
.file:                          ; steel sheet with a folded corner
    lea eax, [r8d + 3]
    lea ebx, [r9d + 1]
    mov ecx, 10
    mov edx, 14
    mov esi, 0xC8C2B6
    call fill_rect
    lea eax, [r8d + 10]
    mov ecx, 3
    mov edx, 3
    mov esi, 0x6E685E
    call fill_rect
    lea eax, [r8d + 5]
    mov ecx, 6
    mov edx, 1
    mov ebx, r9d
    add ebx, 6
    call fill_rect
    add ebx, 3
    call fill_rect
    add ebx, 3
    call fill_rect
    jmp .done
.prog:                          ; iron box with a green lamp
    lea eax, [r8d + 1]
    lea ebx, [r9d + 3]
    mov ecx, 14
    mov edx, 11
    mov esi, 0x3A3530
    call fill_rect
    mov edx, 1
    mov esi, 0x8A8076
    call fill_rect
    lea eax, [r8d + 8]
    lea ebx, [r9d + 8]
    mov esi, 1
    call lamp
    jmp .done
.up:                            ; brass arrow
    lea eax, [r8d + 7]
    lea ebx, [r9d + 4]
    mov ecx, 2
    mov edx, 10
    mov esi, [tc_brass]
    call fill_rect
    lea eax, [r8d + 6]
    lea ebx, [r9d + 5]
    mov ecx, 4
    mov edx, 1
    call fill_rect
    lea eax, [r8d + 5]
    inc ebx
    mov ecx, 6
    call fill_rect
    lea eax, [r8d + 4]
    inc ebx
    mov ecx, 8
    call fill_rect
.done:
    RESTORE
    ret

; EAX x, EBX y, ECX w, EDX h, RSI title, EDI 1 = focused
frame:
    cmp byte [ks_on], 0
    jne ks_frame
    SAVE
    mov r8d, eax
    mov r9d, ebx
    mov r10d, ecx
    mov r11d, edx
    mov r12, rsi
    mov r13d, edi
    add eax, 6                  ; shadow
    add ebx, 6
    mov esi, 0x0A0806
    call fill_rect
    mov eax, r8d                ; iron body with a raised edge
    mov ebx, r9d
    mov esi, C_IRON
    call fill_rect
    mov esi, 0x6E655C
    mov edi, 0x0E0C0A
    push r8
    mov r8d, 2
    call bevel
    pop r8
    lea eax, [r8d + 4]          ; title bar: copper when focused, steel if not
    lea ebx, [r9d + 4]
    lea ecx, [r10d - 8]
    mov edx, 24
    mov esi, 0xA8783C
    mov edi, 0x4A2E12
    test r13d, r13d
    jnz .grad
    mov esi, 0x6A625A
    mov edi, 0x2E2A26
.grad:
    call vgrad
    mov esi, 0xD8B07A
    test r13d, r13d
    jnz .hl
    mov esi, 0x8A8278
.hl:
    mov edx, 1
    call fill_rect
    lea eax, [r8d + 12]         ; rivets at both ends
    lea ebx, [r9d + 16]
    call rivet
    lea eax, [r8d + r10d - 12]
    call rivet
    lea eax, [r8d + r10d - 30]  ; indicator lamp
    mov esi, r13d
    call lamp
    lea eax, [r8d + 24]         ; title
    lea ebx, [r9d + 8]
    mov rdx, r12
    mov esi, [tc_brass]
    test r13d, r13d
    jnz .tc
    mov esi, 0xC8BCA8
.tc:
    mov ecx, r10d
    sub ecx, 64
    shr ecx, 3
    call text_sh
    lea eax, [r8d + 6]          ; recessed content panel
    lea ebx, [r9d + 30]
    lea ecx, [r10d - 12]
    lea edx, [r11d - 38]
    mov esi, [tc_panel]
    call fill_rect
    mov esi, 0x050403
    mov edi, 0x4A423A
    push r8
    mov r8d, 2
    call bevel
    pop r8
    RESTORE
    ret

; ---- desktop, top bar, bottom bar --------------------------------------------

; Riveted steel plates with noise and a little rust, straight into the
; back buffer
draw_plates:
    cmp byte [ks_on], 0
    jne ks_draw_desktop
    SAVE
    xor ebx, ebx                ; y
    xor r10d, r10d              ; y inside the plate
    xor r13d, r13d              ; plate row
.row:
    cmp ebx, [fb_h]
    jae .done
    xor eax, eax
    call pixel_addr
    xor r8d, r8d                ; x
    xor r9d, r9d                ; x inside the plate
    xor r12d, r12d              ; plate column
.px:
    cmp r8d, [fb_w]
    jae .next_row
    cmp r9d, 2                  ; seams
    jb .seam
    cmp r10d, 2
    jb .seam
    je .edge
    cmp r9d, 2
    je .edge
    mov eax, r9d                ; rivets near the plate corners
    sub eax, 10
    cmp r9d, 80
    jb .rx
    sub eax, 140
.rx:
    mov ecx, r10d
    sub ecx, 10
    cmp r10d, 60
    jb .ry
    sub ecx, 100
.ry:
    mov edx, eax
    imul edx, edx
    mov r11d, ecx
    imul r11d, r11d
    add edx, r11d
    cmp edx, 13
    ja .metal
    add eax, ecx
    mov edx, 0x6E655C
    cmp eax, -1
    jge .r2
    mov edx, 0xA59A8E
.r2:
    cmp eax, 1
    jle .put
    mov edx, 0x1C1814
    jmp .put
.metal:
    mov eax, r12d               ; plate tint
    imul eax, 7
    mov ecx, r13d
    imul ecx, 13
    add eax, ecx
    and eax, 3
    lea rcx, [plate_tints]
    mov edx, [rcx + rax * 4]
    mov eax, [g_seed]           ; noise
    imul eax, 1103515245
    add eax, 12345
    mov [g_seed], eax
    mov ecx, eax
    shr ecx, 16
    and ecx, 15
    imul ecx, 0x010101
    add edx, ecx
    sub edx, 0x080808
    shr eax, 24
    cmp eax, 3                  ; occasional rust speck
    ja .put
    mov edx, 0x5A3A22
    jmp .put
.seam:
    mov edx, 0x161310
    jmp .put
.edge:
    mov edx, 0x5A524A
.put:
    mov eax, edx
    call conv
    stosd
    inc r8d
    inc r9d
    cmp r9d, 160
    jb .px
    xor r9d, r9d
    inc r12d
    jmp .px
.next_row:
    inc ebx
    inc r10d
    cmp r10d, 120
    jb .row
    xor r10d, r10d
    inc r13d
    jmp .row
.done:
    RESTORE
    ret

; ECX = base colour, EBX = first row, EDX = rows: a horizontal pipe
pipe_rows:
    SAVE
    mov r8d, ecx
    mov r9d, edx
    xor r10d, r10d
.row:
    cmp r10d, r9d
    jae .done
    mov eax, r10d               ; profile index = row * 32 / rows
    shl eax, 5
    xor edx, edx
    div r9d
    lea rcx, [pipe_profile]
    movzx ecx, byte [rcx + rax]
    mov eax, r8d
    call shade
    mov esi, eax
    xor eax, eax
    mov ecx, [fb_w]
    mov edx, 1
    call fill_rect
    inc ebx
    inc r10d
    jmp .row
.done:
    RESTORE
    ret

; EAX = x, EBX = y, EDX = height: a steel pipe flange with two rivets
flange:
    SAVE
    mov r8d, eax
    mov r9d, ebx
    mov r11d, edx
    xor r10d, r10d
.col:
    cmp r10d, 14
    jae .rivets
    mov eax, r10d               ; vertical profile: shade by column
    shl eax, 5
    xor edx, edx
    mov ecx, 14
    div ecx
    lea rcx, [pipe_profile]
    movzx ecx, byte [rcx + rax]
    mov eax, 0xA09A92
    call shade
    mov esi, eax
    lea eax, [r8d + r10d]
    mov ebx, r9d
    mov ecx, 1
    mov edx, r11d
    call fill_rect
    inc r10d
    jmp .col
.rivets:
    lea eax, [r8d + 7]
    lea ebx, [r9d + 7]
    call rivet
    lea ebx, [r9d + r11d - 8]
    call rivet
    RESTORE
    ret

draw_topbar:
    cmp byte [ks_on], 0
    jne ks_topbar
    SAVE
    mov ecx, 0xC87A40           ; copper pipe
    xor ebx, ebx
    mov edx, TOPBAR_H
    call pipe_rows
    mov eax, 180
.fl:
    mov ebx, 0
    mov edx, TOPBAR_H
    call flange
    add eax, 260
    mov ecx, [fb_w]
    sub ecx, 330                ; keep the right end free for the clock
    cmp eax, ecx
    jl .fl
    mov eax, 14                 ; engraved brand and panel names
    mov ebx, 8
    lea rdx, [s_g_brand]
    mov esi, 0x2A160A
    mov edi, 0xF8D8A8
    mov ecx, 40
    call text_eng
    mov eax, 70
    lea rdx, [s_g_menu]
    mov esi, 0x3A2412
    mov ecx, 60
    call text_eng
    RESTORE
    ret

draw_bottombar:
    cmp byte [ks_on], 0
    jne ks_botbar
    SAVE
    mov ecx, 0xA8A49C           ; steel pipe
    mov ebx, [fb_h]
    sub ebx, BOTBAR_H
    mov edx, BOTBAR_H
    call pipe_rows
    mov r12d, [fb_w]            ; room for text, in characters
    sub r12d, 24
    shr r12d, 3
    mov rdx, [g_msg]            ; message on the right
    test rdx, rdx
    jz .hints
    call g_strlen
    mov r13d, ecx
    lea eax, [ecx * 8]
    neg eax
    add eax, [fb_w]
    sub eax, 14
    mov ebx, [fb_h]
    sub ebx, BOTBAR_H - 6
    mov esi, 0x5A0A04
    mov edi, 0xF0E8E0
    call text_eng
    sub r12d, r13d
    sub r12d, 3
.hints:
    lea rdx, [s_g_hints]
    cmp byte [g_view], 0
    je .h
    lea rdx, [s_g_vhints]
.h:
    mov eax, 12
    mov ebx, [fb_h]
    sub ebx, BOTBAR_H - 6
    mov esi, 0x1E1A16
    mov edi, 0xE8E4DC
    mov ecx, r12d
    call text_eng
    RESTORE
    ret

gui_draw_all:
    SAVE
    call begin_draw
    call draw_plates
    call draw_topbar
    call draw_bottombar
    call gui_draw_files
    call gui_draw_progs
    call begin_draw
    mov eax, [g_cx]
    mov ebx, [g_cy]
    mov ecx, [g_cw]
    mov edx, [g_ch]
    lea rsi, [s_g_clock]
    xor edi, edi
    call frame
    xor eax, eax
    xor ebx, ebx
    mov ecx, [fb_w]
    mov edx, [fb_h]
    call end_draw
    mov byte [g_last_sec], 0xFF
    call gui_tick
    call cursor_draw
    RESTORE
    ret

gui_draw_panels:
    SAVE
    call gui_draw_files
    call gui_draw_progs
    call begin_draw
    call draw_bottombar
    xor eax, eax
    mov ebx, [fb_h]
    sub ebx, BOTBAR_H
    mov ecx, [fb_w]
    mov edx, BOTBAR_H
    call end_draw
    RESTORE
    ret

; ---- clock --------------------------------------------------------------------

; Once a second: top-bar clock and the gauge
gui_tick:
    SAVE
    lea rcx, [efi_time]
    xor edx, edx
    mov rax, [rt]
    EFI [rax + RT_GET_TIME]
    test rax, rax
    jnz .done
    mov al, [efi_time + 6]
    cmp al, [g_last_sec]
    je .done
    mov [g_last_sec], al
    call gui_fmt_time
    call gui_draw_clock
    call cursor_draw
.done:
    RESTORE
    ret

; AL = 0..99 -> two digits at RDI
put2:
    push rdx
    movzx eax, al
    mov dl, 10
    div dl
    add ax, '00'
    stosw
    pop rdx
    ret

; efi_time -> g_tstr "HH:MM:SS", g_dstr "Sat 2026-12-05"
gui_fmt_time:
    SAVE
    lea rdi, [g_tstr]
    mov al, [efi_time + 4]
    call put2
    mov al, ':'
    stosb
    mov al, [efi_time + 5]
    call put2
    mov al, ':'
    stosb
    mov al, [efi_time + 6]
    call put2
    mov byte [rdi], 0
    movzx ebx, word [efi_time]  ; weekday (Sakamoto)
    movzx ecx, byte [efi_time + 2]
    movzx r8d, byte [efi_time + 3]
    cmp ecx, 1
    jb .bad
    cmp ecx, 12
    ja .bad
    cmp ecx, 3
    jae .y
    dec ebx
.y:
    mov eax, ebx
    shr eax, 2
    add eax, ebx
    push rax
    mov eax, ebx
    xor edx, edx
    mov r9d, 100
    div r9d
    mov r9d, eax                ; y / 100
    pop rax
    sub eax, r9d
    shr r9d, 2                  ; y / 400
    add eax, r9d
    lea rdx, [dow_table]
    movzx edx, byte [rdx + rcx - 1]
    add eax, edx
    add eax, r8d
    xor edx, edx
    mov r9d, 7
    div r9d
    lea rsi, [s_g_days]
    lea rsi, [rsi + rdx * 2]
    add rsi, rdx
    lea rdi, [g_dstr]
    movsw
    movsb
    mov al, ' '
    stosb
    jmp .date
.bad:
    lea rdi, [g_dstr]
.date:
    movzx eax, word [efi_time]
    call itoa_dec
    mov al, '-'
    stosb
    mov al, [efi_time + 2]
    call put2
    mov al, '-'
    stosb
    mov al, [efi_time + 3]
    call put2
    mov byte [rdi], 0
    RESTORE
    ret

gui_draw_clock:
    SAVE
    cmp byte [ks_on], 0
    je .pipe_top
    call ks_clockbar
    jmp .gauge
.pipe_top:
    call begin_draw             ; ---- top bar: date and a lit display
    mov eax, [fb_w]
    sub eax, 8 * 8 + 24
    mov r12d, eax               ; display x
    mov ebx, 5
    mov ecx, 8 * 8 + 12
    mov edx, 22
    mov esi, 0x040604
    call fill_rect
    mov esi, 0x2A1A0C
    mov edi, 0xE8B080
    mov r8d, 1
    call bevel
    lea eax, [r12d + 6]
    mov ebx, 8
    lea rdx, [g_tstr]
    mov esi, C_GREEN
    mov ecx, 8
    call text_sh
    lea rdx, [g_dstr]
    call g_strlen
    lea eax, [ecx * 8 + 14]
    neg eax
    add eax, r12d
    lea r13d, [eax - 4]
    mov ebx, 8
    mov esi, 0x2A160A
    mov edi, 0xF8D8A8
    call text_eng_on_pipe       ; (uses R12D = display x as its right edge)
    mov eax, r13d
    xor ebx, ebx
    mov ecx, [fb_w]
    sub ecx, eax
    mov edx, TOPBAR_H
    call end_draw
.gauge:
    call begin_draw             ; ---- the gauge
    mov eax, [g_cx]
    add eax, 8
    mov ebx, [g_cy]
    add ebx, 32
    mov ecx, [g_cw]
    sub ecx, 16
    mov edx, [g_ch]
    sub edx, 42
    mov esi, [tc_panel]
    call fill_rect
    mov r12d, [g_cw]            ; content size
    sub r12d, 12
    mov r13d, [g_ch]
    sub r13d, 38
    mov eax, r12d               ; diameter = min(w - 24, h - 80)
    sub eax, 24
    mov ecx, r13d
    sub ecx, 80
    cmp eax, ecx
    jle .d
    mov eax, ecx
.d:
    shr eax, 1
    cmp eax, 24
    jge .r_ok
    mov eax, 24
.r_ok:
    mov r14d, eax               ; radius
    mov r8d, r12d
    shr r8d, 1
    add r8d, [g_cx]
    add r8d, 6                  ; centre x
    mov r9d, [g_cy]
    add r9d, 30 + 12
    add r9d, r14d               ; centre y

    lea eax, [r8d + 3]          ; shadow, brass rim, dial
    lea ebx, [r9d + 3]
    lea ecx, [r14d + 9]
    mov esi, 0x050403
    call disc
    mov eax, r8d
    mov ebx, r9d
    lea ecx, [r14d + 8]
    mov esi, 0x3A2A14
    call disc
    lea ecx, [r14d + 6]
    mov esi, 0xB8893A
    call disc
    lea ecx, [r14d + 4]
    mov esi, 0xE0B868
    call disc
    lea ecx, [r14d + 2]
    mov esi, 0x5A4220
    call disc
    mov ecx, r14d
    mov esi, 0xD6C8A2
    call disc

    xor r15d, r15d              ; 60 ticks, every fifth one heavy
.tick:
    cmp r15d, 60
    jae .numbers
    mov eax, r15d
    xor edx, edx
    mov ecx, 5
    div ecx
    mov r11d, 1                 ; thickness
    mov ecx, 14                 ; length = radius / 14 (or / 6)
    test edx, edx
    jnz .tlen
    mov r11d, 3
    mov ecx, 6
.tlen:
    mov eax, r14d
    xor edx, edx
    div ecx
    mov r10d, eax
.tdraw:
    mov ecx, r15d
    lea edx, [r14d - 3]
    sub edx, r10d
    push r8
    push r9
    mov eax, r8d
    mov ebx, r9d
    lea r8d, [r14d - 3]
    mov r9d, r11d
    mov esi, 0x2A2016
    call ray
    pop r9
    pop r8
    inc r15d
    jmp .tick

.numbers:
    cmp r14d, 56                ; hour numbers when there is room
    jl .label
    mov r15d, 1
.num:
    cmp r15d, 12
    ja .label
    imul ecx, r15d, 5           ; position index (12 o'clock is 0)
    cmp ecx, 60
    jb .pos
    xor ecx, ecx
.pos:
    mov eax, r14d
    imul eax, 72
    xor edx, edx
    mov r10d, 100
    div r10d
    mov r10d, eax               ; radius for the numbers
    lea rdx, [sin_table]
    movsx eax, word [rdx + rcx * 2]
    imul eax, r10d
    sar eax, 10
    add eax, r8d
    mov r11d, eax
    lea ebx, [ecx + 15]
    cmp ebx, 60
    jb .c
    sub ebx, 60
.c:
    movsx ebx, word [rdx + rbx * 2]
    imul ebx, r10d
    sar ebx, 10
    neg ebx
    add ebx, r9d
    sub ebx, 8
    lea rdx, [hour_labels]
    lea rdx, [rdx + r15 * 4 - 4]
    call g_strlen
    shl ecx, 2
    mov eax, r11d
    sub eax, ecx
    mov esi, 0x2A2016
    mov ecx, 2
    call text_n
    inc r15d
    jmp .num

.label:
    mov eax, r14d               ; maker's label under the centre
    shr eax, 1
    lea ebx, [r9d + eax - 4]
    mov eax, r8d
    sub eax, 20
    lea rdx, [s_g_dial]
    mov esi, 0x6A5A40
    mov ecx, 5
    cmp r14d, 40
    jl .hands
    call text_n

.hands:
    movzx eax, byte [efi_time + 4]  ; hour hand
    xor edx, edx
    mov ecx, 12
    div ecx
    imul ecx, edx, 5
    movzx eax, byte [efi_time + 5]
    xor edx, edx
    mov ebx, 12
    div ebx
    add ecx, eax
    mov eax, r14d
    imul eax, 5
    xor edx, edx
    mov ebx, 10
    div ebx
    push r8
    push r9
    mov r10d, eax
    mov eax, r8d
    mov ebx, r9d
    mov edx, -6
    mov r8d, r10d
    mov r9d, 5
    mov esi, 0x1A1410
    call ray
    pop r9
    pop r8
    movzx ecx, byte [efi_time + 5]  ; minute hand
    mov eax, r14d
    imul eax, 8
    xor edx, edx
    mov ebx, 10
    div ebx
    push r8
    push r9
    mov r10d, eax
    mov eax, r8d
    mov ebx, r9d
    mov edx, -8
    mov r8d, r10d
    mov r9d, 3
    mov esi, 0x1A1410
    call ray
    pop r9
    pop r8
    movzx ecx, byte [efi_time + 6]  ; second hand
    mov eax, r14d
    imul eax, 9
    xor edx, edx
    mov ebx, 10
    div ebx
    push r8
    push r9
    mov r10d, eax
    mov eax, r8d
    mov ebx, r9d
    mov edx, -12
    mov r8d, r10d
    mov r9d, 2
    mov esi, 0xB0281A
    call ray
    pop r9
    pop r8
    mov eax, r8d                ; centre cap
    mov ebx, r9d
    mov ecx, 5
    mov esi, 0xB8893A
    call disc
    mov ecx, 2
    mov esi, 0x3A2A14
    call disc

    lea ebx, [r9d + r14d + 14]  ; big digital time and the date
    mov eax, r8d
    sub eax, 64
    lea rdx, [g_tstr]
    mov esi, [tc_bigshadow]
    mov ecx, 2
    push rax
    push rbx
    add eax, 2
    add ebx, 2
    call text_big
    pop rbx
    pop rax
    mov esi, [tc_bigtime]
    call text_big
    add ebx, 36
    lea rdx, [g_dstr]
    call g_strlen
    shl ecx, 2
    mov eax, r8d
    sub eax, ecx
    mov esi, [tc_brass]
    mov ecx, 20
    call text_sh

    mov eax, [g_cx]
    mov ebx, [g_cy]
    mov ecx, [g_cw]
    mov edx, [g_ch]
    call end_draw
    RESTORE
    ret

; Text on the copper pipe: repaints the pipe behind it first.
; EAX x, EBX y, RDX string, ESI dark, EDI highlight
text_eng_on_pipe:
    SAVE
    mov r8d, eax
    mov r9d, ebx
    mov r10, rdx
    xor r11d, r11d              ; repaint pipe columns from x-4 to the display
.row:
    cmp r11d, TOPBAR_H
    jae .text
    mov eax, r11d
    lea rcx, [pipe_profile]
    movzx ecx, byte [rcx + rax]
    mov eax, 0xC87A40
    call shade
    push rsi
    mov esi, eax
    lea eax, [r8d - 4]
    mov ebx, r11d
    mov ecx, r12d
    sub ecx, eax
    mov edx, 1
    call fill_rect
    pop rsi
    inc r11d
    jmp .row
.text:
    mov eax, r8d
    mov ebx, r9d
    mov rdx, r10
    mov ecx, 20
    call text_eng
    RESTORE
    ret

; A line of squares from the centre outward: a hand or a tick.
; EAX cx, EBX cy, ECX position 0..59, EDX from radius, R8D to radius,
; R9D thickness, ESI colour
ray:
    SAVE
    mov r10d, eax
    mov r11d, ebx
    lea rax, [sin_table]
    movsx r12d, word [rax + rcx * 2]    ; sin
    add ecx, 15
    cmp ecx, 60
    jb .c
    sub ecx, 60
.c:
    movsx r13d, word [rax + rcx * 2]    ; cos
    mov r14d, edx
    mov r15d, r9d
    shr r9d, 1                  ; half thickness
.l:
    cmp r14d, r8d
    jg .done
    mov eax, r12d
    imul eax, r14d
    sar eax, 10
    add eax, r10d
    sub eax, r9d
    mov ebx, r13d
    imul ebx, r14d
    sar ebx, 10
    neg ebx
    add ebx, r11d
    sub ebx, r9d
    mov ecx, r15d
    mov edx, r15d
    call fill_rect
    inc r14d
    jmp .l
.done:
    RESTORE
    ret

; ---- file manager --------------------------------------------------------------

; -> ECX = rows in the file list (".." included)
gui_ftotal:
    movzx ecx, byte [g_has_up]
    add ecx, [g_count]
    ret

; EAX = row -> RSI = entry (0 for ".."), ECX = kind (0 dir, 1 file, 2 program, 3 up)
gui_entry:
    push rax
    push rdx
    cmp byte [g_has_up], 0
    je .noup
    test eax, eax
    jnz .dec
    xor esi, esi
    mov ecx, 3
    jmp .ret
.dec:
    dec eax
.noup:
    mov rdx, [g_order]
    mov eax, [rdx + rax * 4]
    imul rax, rax, G_ENT
    mov rsi, [g_buf]
    add rsi, rax
    xor ecx, ecx
    test dword [rsi + 256], 0x10
    jnz .ret
    mov ecx, 1
    call is_bin
    jnz .ret
    mov ecx, 2
.ret:
    pop rdx
    pop rax
    ret

; RSI = name -> ZF=1 if it ends in ".bin" (any case)
is_bin:
    push rax
    push rcx
    xor ecx, ecx
.l:
    cmp byte [rsi + rcx], 0
    je .e
    inc ecx
    jmp .l
.e:
    cmp ecx, 4
    jb .no
    mov eax, [rsi + rcx - 4]
    or eax, 0x20202000
    cmp eax, '.bin'
    jmp .r
.no:
    or ecx, 1
.r:
    pop rcx
    pop rax
    ret

; Read the current folder (cwd_path) into the list
gui_load_dir:
    SAVE
    mov dword [g_count], 0
    mov byte [g_has_up], 0
    mov dword [g_sel], 0
    mov dword [g_top], 0
    cmp byte [mounted], 0
    je .done
.again:
    mov byte [g_has_up], 0
    cmp byte [cwd_path], 0
    je .root
    mov byte [g_has_up], 1
.root:
    lea rsi, [cwd_path]
    call resolve_path
    jc .bad
    test dword [res_attr], 0x10
    jz .bad
    mov eax, [res_cluster]
    mov rdx, [res_size]
    lea r15, [gui_cb_collect]
    call dir_iter
    call gui_sort
    jmp .done
.bad:
    cmp byte [cwd_path], 0      ; the folder is gone: back to the root
    je .done
    mov byte [cwd_path], 0
    jmp .again
.done:
    RESTORE
    ret

gui_cb_collect:
    SAVE
    mov eax, [g_count]
    cmp eax, G_MAX
    jae .full
    test dword [ent_attr], 0x02     ; hidden
    jnz .skip
    imul r8, rax, G_ENT
    add r8, [g_buf]
    lea rsi, [ent_name]
    xor ecx, ecx
.cp:
    mov dl, [rsi + rcx]
    mov [r8 + rcx], dl
    test dl, dl
    jz .copied
    inc ecx
    cmp ecx, 255
    jb .cp
    mov byte [r8 + rcx], 0
.copied:
    mov edx, [ent_attr]
    mov [r8 + 256], edx
    mov rdx, [ent_size]
    mov [r8 + 264], rdx
    mov rdx, [g_order]
    mov [rdx + rax * 4], eax
    inc dword [g_count]
.skip:
    RESTORE
    clc
    ret
.full:
    RESTORE
    stc
    ret

; Folders first, then by name (insertion sort of g_order)
gui_sort:
    SAVE
    mov r12, [g_order]
    mov r13d, [g_count]
    mov ecx, 1
.outer:
    cmp ecx, r13d
    jae .done
    mov r14d, [r12 + rcx * 4]
    mov edx, ecx
.inner:
    test edx, edx
    jz .place
    mov r15d, [r12 + rdx * 4 - 4]
    mov eax, r14d
    mov ebx, r15d
    call gui_cmp
    jnc .place
    mov [r12 + rdx * 4], r15d
    dec edx
    jmp .inner
.place:
    mov [r12 + rdx * 4], r14d
    inc ecx
    jmp .outer
.done:
    RESTORE
    ret

; EAX, EBX = entry numbers -> CF=1 if EAX sorts first
gui_cmp:
    SAVE
    mov rsi, [g_buf]
    imul rax, rax, G_ENT
    add rsi, rax
    mov rdi, [g_buf]
    imul rbx, rbx, G_ENT
    add rdi, rbx
    mov eax, [rsi + 256]
    and eax, 0x10
    mov edx, [rdi + 256]
    and edx, 0x10
    cmp eax, edx
    je .names
    ja .less
    jmp .notless
.names:
    call str_icmp
    jb .less
.notless:
    RESTORE
    clc
    ret
.less:
    RESTORE
    stc
    ret

; RSI, RDI = strings -> flags as for an unsigned compare, ignoring case
str_icmp:
    push rax
    push rbx
    push rsi
    push rdi
.l:
    mov al, [rsi]
    mov bl, [rdi]
    cmp al, 'a'
    jb .a
    cmp al, 'z'
    ja .a
    sub al, 32
.a:
    cmp bl, 'a'
    jb .b
    cmp bl, 'z'
    ja .b
    sub bl, 32
.b:
    cmp al, bl
    jne .r
    test al, al
    jz .r
    inc rsi
    inc rdi
    jmp .l
.r:
    pop rdi
    pop rsi
    pop rbx
    pop rax
    ret

; Reload the folder but keep the selection
gui_reload:
    push qword [g_sel]
    push qword [g_top]
    call gui_load_dir
    pop rax
    mov [g_top], eax
    pop rax
    mov [g_sel], eax
    lea rsi, [g_sel]
    lea rdi, [g_top]
    call gui_ftotal
    mov edx, [g_flrows]
    jmp clamp_sel

; RSI = &sel, RDI = &top, ECX = total, EDX = visible rows: keep both valid
clamp_sel:
    push rax
    push rbx
    mov eax, [rsi]
    cmp eax, ecx
    jl .s1
    lea eax, [ecx - 1]
.s1:
    test eax, eax
    jns .s2
    xor eax, eax
.s2:
    mov [rsi], eax
    cmp eax, [rdi]
    jge .a
    mov [rdi], eax
.a:
    mov ebx, [rdi]
    add ebx, edx
    cmp eax, ebx
    jl .b
    lea ebx, [eax + 1]
    sub ebx, edx
    mov [rdi], ebx
.b:
    mov ebx, ecx
    sub ebx, edx
    jns .c
    xor ebx, ebx
.c:
    cmp [rdi], ebx
    jle .d
    mov [rdi], ebx
.d:
    cmp dword [rdi], 0
    jge .e
    mov dword [rdi], 0
.e:
    pop rbx
    pop rax
    ret

; EBX = scan code, RSI = &sel, RDI = &top, ECX = total, EDX = rows.
; CF=1 if it was a movement key (and the selection moved).
list_nav:
    push rax
    mov eax, [rsi]
    cmp ebx, SC_UP
    jne .1
    dec eax
    jmp .set
.1:
    cmp ebx, SC_DOWN
    jne .2
    inc eax
    jmp .set
.2:
    cmp ebx, SC_PGUP
    jne .3
    sub eax, edx
    jmp .set
.3:
    cmp ebx, SC_PGDN
    jne .4
    add eax, edx
    jmp .set
.4:
    cmp ebx, SC_HOME
    jne .5
    xor eax, eax
    jmp .set
.5:
    cmp ebx, SC_END
    jne .no
    mov eax, ecx
    dec eax
.set:
    mov [rsi], eax
    call clamp_sel
    pop rax
    stc
    ret
.no:
    pop rax
    clc
    ret

gui_draw_files:
    SAVE
    call begin_draw
    mov eax, [g_fx]
    mov ebx, [g_fy]
    mov ecx, [g_fw]
    mov edx, [g_fh]
    lea rsi, [s_g_files]
    cmp byte [g_view], 0
    je .t
    lea rsi, [s_g_viewer]
.t:
    xor edi, edi
    cmp byte [g_focus], 0
    sete dil
    call frame
    cmp byte [g_view], 0
    je .list
    call gui_draw_view
    jmp .flush
.list:
    call gui_draw_filelist
.flush:
    lea rsi, [g_fo]
    call end_draw_rect
    RESTORE
    ret

gui_draw_filelist:
    SAVE
    mov r12d, [g_fw]            ; characters across
    sub r12d, 28
    shr r12d, 3
    mov eax, [g_fx]             ; "LABEL: /path"
    add eax, 14
    mov ebx, [g_fy]
    add ebx, 36
    cmp byte [mounted], 0
    jne .mounted
    lea rdx, [s_g_nomount]
    mov esi, [tc_brass]
    mov ecx, r12d
    call text_sh
    add ebx, 30
    lea rdx, [s_g_nomount2]
    mov esi, [tc_dim]
    call text_sh
    jmp .done
.mounted:
    lea rdx, [m_label]
    cmp byte [rdx], 0
    jne .lab
    lea rdx, [s_no_label]
.lab:
    call g_strlen
    mov r13d, ecx
    mov ecx, r12d
    mov esi, [tc_dim]
    call text_sh
    lea eax, [eax + r13d * 8]
    lea rdx, [s_g_colon]
    call text_sh
    add eax, 16
    sub r12d, r13d
    sub r12d, 2
    lea rdx, [cwd_path]
    cmp byte [rdx], 0
    jne .path
    lea rdx, [s_slash]
.path:
    mov ecx, r12d
    mov esi, [tc_brass]
    call text_sh
    mov eax, [g_fx]             ; separator
    add eax, 10
    mov ebx, [g_fy]
    add ebx, 56
    mov ecx, [g_fw]
    sub ecx, 20
    mov edx, 1
    mov esi, [tc_sep]
    call fill_rect

    call gui_ftotal
    mov r14d, ecx               ; total
    test ecx, ecx
    jnz .rows
    mov eax, [g_flx]
    add eax, 4
    mov ebx, [g_fly]
    add ebx, 2
    lea rdx, [s_g_empty]
    mov esi, [tc_dim]
    mov ecx, 40
    call text_sh
    jmp .done
.rows:
    xor r15d, r15d              ; visible row
.row:
    cmp r15d, [g_flrows]
    jae .scroll
    mov eax, [g_top]
    add eax, r15d
    cmp eax, r14d
    jae .scroll
    mov r13d, eax               ; entry number
    mov ebx, r15d
    imul ebx, G_ROW
    add ebx, [g_fly]
    mov r12d, ebx               ; row y
    cmp r13d, [g_sel]
    jne .nosel
    mov eax, [g_flx]
    sub eax, 2
    mov ecx, [g_flw]
    add ecx, 4
    mov edx, G_ROW
    mov esi, [tc_sel_off]
    cmp byte [g_focus], 0
    jne .sc
    mov esi, [tc_sel]
.sc:
    call fill_rect
    cmp byte [g_focus], 0
    jne .nosel
    mov ecx, 3
    mov esi, [tc_mark]
    call fill_rect
.nosel:
    mov eax, r13d
    call gui_entry
    mov r10, rsi
    mov r11d, ecx               ; kind
    mov eax, [g_flx]
    add eax, 6
    lea ebx, [r12d + 2]
    call icon
    mov eax, [g_flx]
    add eax, 28
    lea rdx, [s_g_up]
    mov esi, [tc_brass]
    cmp r11d, 3
    je .name
    mov rdx, r10
    mov esi, [tc_brass]
    test r11d, r11d
    jz .name
    mov esi, [tc_prog]
    cmp r11d, 2
    je .name
    mov esi, [tc_text]
.name:
    cmp r13d, [g_sel]
    jne .nc
    cmp byte [g_focus], 0
    jne .nc
    mov esi, [tc_seltext]
.nc:
    mov ecx, [g_flw]
    sub ecx, 28 + 11 * 8
    shr ecx, 3
    call text_sh
    cmp r11d, 3                 ; right column: size or <DIR>
    je .next
    lea rdi, [g_numstr]
    lea rdx, [s_g_dir]
    mov esi, [tc_dim]
    test r11d, r11d
    jz .right
    mov rax, [r10 + 264]
    call fmt_size
    lea rdx, [g_numstr]
.right:
    call g_strlen
    mov eax, [g_flx]
    add eax, [g_flw]
    sub eax, 6
    shl ecx, 3
    sub eax, ecx
    mov ecx, 12
    call text_sh
.next:
    inc r15d
    jmp .row
.scroll:
    mov eax, [g_fx]             ; scroll bar
    add eax, [g_fw]
    sub eax, 20
    mov ebx, [g_fly]
    mov ecx, [g_flrows]
    imul ecx, G_ROW
    mov edx, r14d
    mov esi, [g_top]
    mov edi, [g_flrows]
    call scrollbar
.done:
    RESTORE
    ret

; EAX x, EBX y, ECX track height, EDX total, ESI top, EDI visible rows
scrollbar:
    SAVE
    cmp edx, edi
    jbe .done
    mov r8d, eax
    mov r9d, ebx
    mov r10d, ecx
    mov r11d, edx
    mov r12d, esi
    mov r13d, edi
    mov edx, ecx
    mov ecx, 8
    mov esi, [tc_track]
    call fill_rect
    mov eax, r10d               ; thumb length
    imul eax, r13d
    xor edx, edx
    div r11d
    cmp eax, 10
    jge .l
    mov eax, 10
.l:
    mov r13d, eax
    mov eax, r10d               ; thumb position
    imul eax, r12d
    xor edx, edx
    div r11d
    lea ebx, [r9d + eax]
    mov eax, r9d
    add eax, r10d
    sub eax, r13d
    cmp ebx, eax
    jle .p
    mov ebx, eax
.p:
    lea eax, [r8d + 1]
    mov ecx, 6
    mov edx, r13d
    mov esi, [tc_thumb]
    call fill_rect
    mov ecx, 2
    mov esi, [tc_thumbhi]
    call fill_rect
.done:
    RESTORE
    ret

; RAX = bytes, RDI = buffer -> "123 B" / "45 KB" / "6 MB"
fmt_size:
    push rax
    push rsi
    push rdi
    lea rsi, [s_g_b]
    cmp rax, 1024
    jb .n
    lea rsi, [s_kb]
    cmp rax, 1 << 20
    jb .k
    shr rax, 20
    lea rsi, [s_mb]
    jmp .n
.k:
    shr rax, 10
.n:
    call itoa_dec
.cp:
    lodsb
    stosb
    test al, al
    jnz .cp
    pop rdi
    pop rsi
    pop rax
    ret

; ---- text viewer ---------------------------------------------------------------

gui_draw_view:
    SAVE
    mov eax, [g_fx]
    add eax, 14
    mov ebx, [g_fy]
    add ebx, 36
    lea rdx, [g_vname]
    mov esi, [tc_brass]
    mov ecx, 40
    call text_sh
    call g_strlen
    cmp ecx, 40
    jbe .nl_ok
    mov ecx, 40
.nl_ok:
    lea r12d, [eax + ecx * 8 + 16]
    lea rdi, [g_numstr]
    mov rax, [g_vsize]
    call fmt_size
    lea rdx, [g_numstr]
    mov eax, r12d
    mov esi, [tc_dim]
    mov ecx, 12
    call text_sh
    mov eax, [g_fx]
    add eax, 10
    mov ebx, [g_fy]
    add ebx, 56
    mov ecx, [g_fw]
    sub ecx, 20
    mov edx, 1
    mov esi, [tc_sep]
    call fill_rect

    mov r12, [g_vbuf]
    mov r13, r12
    add r13, [g_vsize]
    add r12, [g_vtop]
    xor r14d, r14d              ; row
.line:
    cmp r14d, [g_vrows]
    jae .done
    xor r15d, r15d              ; column
.ch:
    cmp r12, r13
    jae .done
    movzx ecx, byte [r12]
    inc r12
    cmp cl, 10
    je .nl
    cmp cl, 13
    je .ch
    cmp cl, 9
    je .tab
    cmp cl, 32
    jb .dot
    cmp cl, 126
    jbe .draw
.dot:
    mov cl, '.'
.draw:
    cmp r15d, [g_vcols]
    jae .ch
    mov eax, r15d
    shl eax, 3
    add eax, [g_fx]
    add eax, 14
    mov ebx, r14d
    shl ebx, 4
    add ebx, [g_fy]
    add ebx, 62
    mov esi, [tc_text]
    mov ebp, -1
    call draw_char
    inc r15d
    jmp .ch
.tab:
    add r15d, 4
    and r15d, -4
    jmp .ch
.nl:
    inc r14d
    jmp .line
.done:
    RESTORE
    ret

; RSI = file name in the current folder: load it into the viewer
gui_view_open:
    cmp qword [g_vbuf], 0
    jne .have
    lea rax, [s_g_nomem_short]
    mov [g_msg], rax
    mov byte [g_redraw], 1
    ret
.have:
    mov r12, rsi
    call make_path
    lea rsi, [path_buf]
    call resolve_path
    jc .err
    test dword [res_attr], 0x10
    jnz .err
    mov rdx, [res_size]
    cmp rdx, G_VIEW_MAX
    jbe .sz
    mov edx, G_VIEW_MAX
.sz:
    mov eax, [res_cluster]
    call stream_start
    mov rdi, [g_vbuf]
    xor r13d, r13d
.read:
    call stream_next
    jc .io
    test rcx, rcx
    jz .loaded
    add r13, rcx
    mov rsi, [clus_buf]
    rep movsb
    jmp .read
.io:
    lea rax, [s_g_readerr]
    mov [g_msg], rax
.loaded:
    mov [g_vsize], r13
    mov qword [g_vtop], 0
    mov rsi, r12
    lea rdi, [g_vname]
    mov ecx, 60
.nm:
    lodsb
    stosb
    test al, al
    jz .named
    loop .nm
    mov byte [rdi], 0
.named:
    mov byte [g_view], 1
    mov byte [g_focus], 0
    mov byte [g_redraw], 1
    ret
.err:
    lea rax, [s_g_readerr]
    mov [g_msg], rax
    mov byte [g_redraw], 1
    ret

view_down:
    mov rax, [g_vtop]
    mov rdx, [g_vbuf]
.l:
    cmp rax, [g_vsize]
    jae .r
    cmp byte [rdx + rax], 10
    je .nl
    inc rax
    jmp .l
.nl:
    inc rax
    cmp rax, [g_vsize]
    jae .r
    mov [g_vtop], rax
.r:
    ret

view_up:
    mov rax, [g_vtop]
    test rax, rax
    jz .r
    mov rdx, [g_vbuf]
    dec rax
.l:
    test rax, rax
    jz .set
    cmp byte [rdx + rax - 1], 10
    je .set
    dec rax
    jmp .l
.set:
    mov [g_vtop], rax
.r:
    ret

; R12D = scan code, R13D = character
gui_view_key:
    mov byte [g_redraw], 1
    cmp r12d, SC_ESC
    je .close
    cmp r12d, SC_LEFT
    je .close
    cmp r13d, 8
    je .close
    mov eax, r13d
    or eax, 0x20
    cmp eax, 'q'
    je .close
    cmp r12d, SC_DOWN
    je view_down
    cmp r12d, SC_UP
    je view_up
    cmp r12d, SC_HOME
    jne .end
    mov qword [g_vtop], 0
    ret
.end:
    mov r14d, [g_vrows]
    cmp r12d, SC_END
    jne .pgdn
    mov rax, [g_vsize]
    mov [g_vtop], rax
    jmp .ups
.pgdn:
    cmp r12d, SC_PGDN
    jne .pgup
.downs:
    call view_down
    dec r14d
    jnz .downs
    ret
.pgup:
    cmp r12d, SC_PGUP
    jne .none
.ups:
    call view_up
    dec r14d
    jnz .ups
    ret
.none:
    mov byte [g_redraw], 0
    ret
.close:
    mov byte [g_view], 0
    ret

; ---- program launcher ------------------------------------------------------------

; Find .bin programs in the usual folders; keep the ones that really are
; AsmOS programs (they start with "ASMOSPRG")
gui_scan_programs:
    SAVE
    mov dword [g_pcount], 0
    mov dword [g_psel], 0
    mov dword [g_ptop], 0
    cmp byte [mounted], 0
    je .done
    lea r12, [g_prog_dirs]
.dir:
    mov eax, [r12]
    test eax, eax
    jz .validate
    lea rsi, [img_base]
    add rsi, rax
    call resolve_path
    jc .next
    test dword [res_attr], 0x10
    jz .next
    lea rsi, [canon_buf]
    lea rdi, [g_folder]
.cf:
    lodsb
    stosb
    test al, al
    jnz .cf
    mov eax, [res_cluster]
    mov rdx, [res_size]
    lea r15, [gui_cb_prog]
    call dir_iter
.next:
    add r12, 4
    jmp .dir
.validate:
    xor r13d, r13d              ; read index
    xor r14d, r14d              ; write index
    mov dword [g_nsch], 0
.v:
    cmp r13d, [g_pcount]
    jae .vdone
    imul rsi, r13, G_PENT
    add rsi, [g_progs]
    mov r15, rsi
    call resolve_path
    jc .drop
    test dword [res_attr], 0x10
    jnz .drop
    mov eax, [res_cluster]
    mov rdx, [res_size]
    call stream_start
    call stream_next
    jc .drop
    cmp byte [r15 + G_PKIND], PK_PROG
    jne .scheme
    cmp rcx, 8
    jb .scheme
    mov rax, [clus_buf]
    mov rdx, 'ASMOSPRG'
    cmp [rax], rdx
    jne .scheme
    cmp r13d, r14d
    je .keep
    imul rdi, r14, G_PENT
    add rdi, [g_progs]
    mov rsi, r15
    mov ecx, G_PENT
    rep movsb
.keep:
    inc r14d
.drop:
    inc r13d
    jmp .v
.scheme:                        ; something a scheme may be in?
    mov rsi, [clus_buf]
    call ks_sniff
    jc .drop
    mov byte [r15 + G_PKIND], PK_SCHEME
    mov eax, [g_nsch]
    imul rdi, rax, G_PENT
    add rdi, [g_schs]
    mov rsi, r15
    mov ecx, G_PENT
    rep movsb
    inc dword [g_nsch]
    jmp .drop
.vdone:
    mov ecx, [g_nsch]           ; schemes found: offer the built-in look too
    test ecx, ecx
    jnz .builtin
    cmp byte [ks_on], 0
    je .count
.builtin:
    cmp r14d, G_PMAX
    jae .count
    imul rdi, r14, G_PENT
    add rdi, [g_progs]
    lea rsi, [s_ks_builtin_name]
    mov ecx, 32
    rep movsb
    imul rdi, r14, G_PENT
    add rdi, [g_progs]
    mov qword [rdi + 256], 0
    mov dword [rdi + 264], 0
    mov byte [rdi + G_PKIND], PK_BUILTIN
    inc r14d
    mov ecx, G_PMAX             ; then the scheme files
    sub ecx, r14d
    cmp ecx, [g_nsch]
    jbe .copy
    mov ecx, [g_nsch]
.copy:
    imul rdi, r14, G_PENT
    add rdi, [g_progs]
    add r14d, ecx
    imul ecx, ecx, G_PENT
    mov rsi, [g_schs]
    rep movsb
.count:
    mov [g_pcount], r14d
.done:
    RESTORE
    ret

gui_cb_prog:
    SAVE
    test dword [ent_attr], 0x10
    jnz .ret
    lea rsi, [ent_name]
    mov r9d, PK_PROG            ; .bin: a program, or a scheme in MacBinary
    xor r10d, r10d
    call is_bin
    je .take
    mov r9d, PK_SCHEME
    cmp word [rsi], '._'        ; AppleDouble: resource fork of NAME
    jne .ext
    mov r10d, 2
    cmp byte [rsi + 2], 0
    jne .take
.ext:
    call ks_scheme_ext
    jne .ret
.take:
    mov eax, [g_pcount]
    cmp eax, G_PMAX
    jae .stop
    imul r8, rax, G_PENT
    add r8, [g_progs]
    lea rsi, [g_folder]
    xor ecx, ecx
.f:
    mov al, [rsi + rcx]
    test al, al
    jz .fe
    cmp ecx, 200
    jae .ret
    mov [r8 + rcx], al
    inc ecx
    jmp .f
.fe:
    mov byte [r8 + rcx], '/'
    inc ecx
    lea eax, [ecx + r10d]
    mov [r8 + 264], eax         ; where the name starts
    mov [r8 + G_PKIND], r9b
    lea rsi, [ent_name]
.n:
    mov al, [rsi]
    mov [r8 + rcx], al
    test al, al
    jz .ne
    inc rsi
    inc ecx
    cmp ecx, 255
    jb .n
    mov byte [r8 + rcx], 0
.ne:
    mov rax, [ent_size]
    mov [r8 + 256], rax
    inc dword [g_pcount]
.ret:
    RESTORE
    clc
    ret
.stop:
    RESTORE
    stc
    ret

; RSI = program file name -> RDX = description
prog_desc:
    push rax
    push rdi
    lea rax, [prog_descs]
.l:
    mov edi, [rax]
    test edi, edi
    jz .none
    lea rdx, [img_base]
    add rdi, rdx
    call str_icmp
    je .found
    add rax, 8
    jmp .l
.found:
    mov edx, [rax + 4]
    lea rax, [img_base]
    add rdx, rax
    jmp .r
.none:
    lea rdx, [s_g_generic]
.r:
    pop rdi
    pop rax
    ret

gui_draw_progs:
    SAVE
    call begin_draw
    mov eax, [g_px]
    mov ebx, [g_py]
    mov ecx, [g_pw]
    mov edx, [g_ph]
    lea rsi, [s_g_progs]
    xor edi, edi
    cmp byte [g_focus], 1
    sete dil
    call frame
    mov r14d, [g_pcount]
    test r14d, r14d
    jnz .rows
    mov eax, [g_plx]
    add eax, 4
    mov ebx, [g_ply]
    add ebx, 4
    mov ecx, [g_plw]
    shr ecx, 3
    lea rdx, [s_g_noprogs]
    mov esi, [tc_brass]
    call text_sh
    add ebx, 20
    lea rdx, [s_g_noprogs2]
    mov esi, [tc_dim]
    call text_sh
    jmp .flush
.rows:
    xor r15d, r15d
.row:
    cmp r15d, [g_plrows]
    jae .scroll
    mov eax, [g_ptop]
    add eax, r15d
    cmp eax, r14d
    jae .scroll
    mov r13d, eax
    mov ebx, r15d
    imul ebx, G_PROW
    add ebx, [g_ply]
    mov r12d, ebx
    cmp r13d, [g_psel]
    jne .nosel
    mov eax, [g_plx]
    sub eax, 2
    mov ecx, [g_plw]
    add ecx, 4
    mov edx, G_PROW - 2
    mov esi, [tc_sel_off]
    cmp byte [g_focus], 1
    jne .sc
    mov esi, [tc_sel]
.sc:
    call fill_rect
    cmp byte [g_focus], 1
    jne .nosel
    mov ecx, 3
    mov esi, [tc_mark]
    call fill_rect
.nosel:
    imul r10, r13, G_PENT
    add r10, [g_progs]
    mov eax, [g_plx]
    add eax, 6
    lea ebx, [r12d + 9]
    mov ecx, 2
    cmp byte [r10 + G_PKIND], PK_PROG
    je .icon
    call ks_icon
    jmp .icon_done
.icon:
    call icon
.icon_done:
    mov eax, [r10 + 264]
    lea r11, [r10 + rax]        ; file name
    mov eax, [g_plx]
    add eax, 28
    lea ebx, [r12d + 1]
    mov rdx, r11
    mov esi, [tc_prog]
    cmp r13d, [g_psel]
    jne .nc
    cmp byte [g_focus], 1
    jne .nc
    mov esi, [tc_seltext]
.nc:
    mov ecx, [g_plw]
    sub ecx, 28 + 10 * 8
    shr ecx, 3
    call text_sh
    mov rsi, r11
    cmp byte [r10 + G_PKIND], PK_PROG
    je .pdesc
    call ks_entry_desc
    jmp .desc
.pdesc:
    call prog_desc
.desc:
    add ebx, 17
    mov esi, [tc_dim]
    mov ecx, [g_plw]
    sub ecx, 32
    shr ecx, 3
    call text_sh
    cmp byte [r10 + G_PKIND], PK_BUILTIN
    je .row_next
    lea rdi, [g_numstr]
    mov rax, [r10 + 256]
    call fmt_size
    lea rdx, [g_numstr]
    call g_strlen
    mov eax, [g_plx]
    add eax, [g_plw]
    sub eax, 6
    shl ecx, 3
    sub eax, ecx
    lea ebx, [r12d + 1]
    mov esi, [tc_dim]
    mov ecx, 12
    call text_sh
.row_next:
    inc r15d
    jmp .row
.scroll:
    mov eax, [g_px]
    add eax, [g_pw]
    sub eax, 20
    mov ebx, [g_ply]
    mov ecx, [g_plrows]
    imul ecx, G_PROW
    mov edx, r14d
    mov esi, [g_ptop]
    mov edi, [g_plrows]
    call scrollbar
.flush:
    lea rsi, [g_po]
    call end_draw_rect
    RESTORE
    ret

; RSI = file name -> g_runbuf = name, plus " " and g_args if there are any
build_run:
    push rax
    push rsi
    push rdi
    lea rdi, [g_runbuf]
    mov ecx, 255
.n:
    lodsb
    test al, al
    jz .ne
    stosb
    loop .n
.ne:
    cmp byte [g_args], 0
    je .end
    mov al, ' '
    stosb
    lea rsi, [g_args]
.a:
    lodsb
    stosb
    test al, al
    jnz .a
    dec rdi
.end:
    mov byte [rdi], 0
    pop rdi
    pop rsi
    pop rax
    ret

; Run g_runbuf (relative to cwd_path) in the terminal window, then come back
gui_exec:
    SAVE
    mov byte [defer_flush], 0
    call draw_desktop
    call con_clear
    lea rsi, [s_g_running]
    mov eax, 0x7FDBFF
    call con_puts_color
    lea rsi, [g_runbuf]
    call con_puts
    mov al, 10
    call con_putc
    mov byte [gfx_used], 0
    lea rsi, [g_runbuf]
    call cmd_run
    mov byte [want_gui], 0      ; back to the desktop anyway
    cmp byte [gfx_used], 0      ; programs that drew already waited for a key
    jne .back
    lea rsi, [s_g_return]
    mov eax, 0x7FDBFF
    call con_puts_color
    call kbd_getchar
.back:
    call gui_remount
    mov byte [g_redraw], 2
    RESTORE
    ret

; Run the selected launcher program from its own folder (so it finds its
; data files, e.g. pci.ids for hwinfo)
gui_run_prog:
    cmp dword [g_pcount], 0
    je .ret
    mov eax, [g_psel]
    imul r12, rax, G_PENT
    add r12, [g_progs]
    cmp byte [r12 + G_PKIND], PK_PROG
    jne ks_gui_entry
    lea rsi, [cwd_path]
    lea rdi, [g_saved_cwd]
    mov ecx, PATH_MAX
    rep movsb
    mov ecx, [r12 + 264]        ; folder = path up to the last '/'
    dec ecx
    mov rsi, r12
    lea rdi, [cwd_path]
    rep movsb
    mov byte [rdi], 0
    mov eax, [r12 + 264]
    lea rsi, [r12 + rax]
    call build_run
    call gui_exec
    lea rsi, [g_saved_cwd]
    lea rdi, [cwd_path]
    mov ecx, PATH_MAX
    rep movsb
    jmp gui_after_run
.ret:
    ret

gui_after_run:
    call gui_scan_programs
    jmp gui_reload

; After a program (cam.bin takes the USB controller over): find the volume
; again by its serial number and keep the current folder
gui_remount:
    SAVE
    lea rsi, [cwd_path]
    lea rdi, [g_rm_cwd]
    mov ecx, PATH_MAX
    rep movsb
    mov r12d, [m_serial]
    mov r13b, [mounted]
    mov byte [mounted], 0
    call scan_volumes
    xor ebx, ebx
.l:
    cmp ebx, [vol_count]
    jae .any
    mov eax, ebx
    call fs_mount
    jc .n
    test r13b, r13b
    jz .restore
    cmp [m_serial], r12d
    je .restore
.n:
    inc ebx
    jmp .l
.any:
    cmp dword [vol_count], 0
    je .done
    xor eax, eax
    call fs_mount
    jmp .done
.restore:
    lea rsi, [g_rm_cwd]
    lea rdi, [cwd_path]
    mov ecx, PATH_MAX
    rep movsb
.done:
    RESTORE
    ret

; Ask for arguments. RDX = program name. CF=1 if cancelled.
gui_ask_args:
    SAVE
    mov r12, rdx
    mov byte [g_args], 0
    xor r13d, r13d              ; length
.draw:
    call begin_draw
    mov eax, [fb_w]
    sub eax, 520
    shr eax, 1
    mov r8d, eax
    mov ebx, [fb_h]
    sub ebx, 140
    shr ebx, 1
    mov r9d, ebx
    mov ecx, 520
    mov edx, 140
    lea rsi, [s_g_args_t]
    mov edi, 1
    call frame
    lea eax, [r8d + 18]
    lea ebx, [r9d + 40]
    lea rdx, [s_g_prog]
    mov esi, [tc_dim]
    mov ecx, 9
    call text_sh
    add eax, 9 * 8
    mov rdx, r12
    mov esi, [tc_prog]
    mov ecx, 50
    call text_sh
    lea eax, [r8d + 16]         ; input field
    lea ebx, [r9d + 64]
    mov ecx, 488
    mov edx, 24
    mov esi, 0x040604
    call fill_rect
    mov esi, 0x050403
    mov edi, 0x6E655C
    push r8
    mov r8d, 2
    call bevel
    pop r8
    lea eax, [r8d + 24]
    lea ebx, [r9d + 68]
    lea rdx, [g_args]
    mov esi, C_GREEN
    mov ecx, 60
    call text_sh
    lea eax, [r8d + 24]         ; cursor
    lea eax, [eax + r13d * 8]
    lea ebx, [r9d + 82]
    mov ecx, 8
    mov edx, 2
    mov esi, C_GREEN
    call fill_rect
    lea eax, [r8d + 18]
    lea ebx, [r9d + 104]
    lea rdx, [s_g_args_hint]
    mov esi, [tc_dim]
    mov ecx, 60
    call text_sh
    mov eax, r8d
    mov ebx, r9d
    mov ecx, 526
    mov edx, 146
    call end_draw
    call cursor_draw
.key:
    call gui_readkey
    test eax, eax
    jnz .got
    mov ecx, 10000
    mov rax, [bs]
    EFI [rax + BS_STALL]
    jmp .key
.got:
    mov ebx, eax
    shr ebx, 16
    movzx eax, ax
    cmp ebx, SC_ESC
    je .cancel
    cmp eax, 13
    je .ok
    cmp eax, 8
    jne .ch
    test r13d, r13d
    jz .key
    dec r13d
    lea rdx, [g_args]
    mov byte [rdx + r13], 0
    jmp .draw
.ch:
    cmp eax, 32
    jb .key
    cmp eax, 126
    ja .key
    cmp r13d, 60
    jae .key
    lea rdx, [g_args]
    mov [rdx + r13], al
    inc r13d
    mov byte [rdx + r13], 0
    jmp .draw
.ok:
    mov byte [g_redraw], 2
    RESTORE
    clc
    ret
.cancel:
    mov byte [g_args], 0
    mov byte [g_redraw], 2
    RESTORE
    stc
    ret

; ---- input ---------------------------------------------------------------------

; -> EAX = scan code << 16 | character, 0 if no key is waiting
gui_readkey:
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    mov rcx, [conin]
    lea rdx, [key]
    EFI [rcx + CONIN_READKEY]
    test rax, rax
    jnz .none
    mov eax, [key]              ; ScanCode (low word), UnicodeChar (high word)
    ror eax, 16
    jmp .ret
.none:
    xor eax, eax
.ret:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    ret

; EAX = key from gui_readkey
gui_key:
    mov r12d, eax
    shr r12d, 16                ; scan code
    movzx r13d, ax              ; character
    cmp qword [g_msg], 0
    je .nomsg
    mov qword [g_msg], 0
    mov byte [g_redraw], 1
.nomsg:
    cmp byte [g_view], 0
    jne gui_view_key
    cmp r12d, SC_ESC
    jne .not_esc
    mov byte [g_quit], 1
    ret
.not_esc:
    cmp r13d, 9
    jne .not_tab
    xor byte [g_focus], 1
    mov byte [g_redraw], 1
    ret
.not_tab:
    cmp r12d, SC_F5
    je .refresh
    mov eax, r13d
    or eax, 0x20
    cmp eax, 'd'
    je .disks
    cmp byte [g_focus], 0
    je gui_files_key
    jmp gui_progs_key
.refresh:
    call gui_scan_programs
    call gui_reload
    mov byte [g_redraw], 1
    ret
.disks:
    call gui_remount
    call gui_scan_programs
    call gui_reload
    lea rax, [s_g_rescanned]
    cmp byte [mounted], 0
    jne .m
    lea rax, [s_g_novol]
.m:
    mov [g_msg], rax
    mov byte [g_redraw], 1
    ret

gui_files_key:
    mov ebx, r12d
    lea rsi, [g_sel]
    lea rdi, [g_top]
    call gui_ftotal
    mov edx, [g_flrows]
    call list_nav
    jc .moved
    cmp r13d, 13
    je gui_open_sel
    cmp ebx, SC_RIGHT
    je gui_open_sel
    cmp r13d, 8
    je .up
    cmp ebx, SC_LEFT
    je .up
    mov eax, r13d
    or eax, 0x20
    cmp eax, 'a'
    je .args
    ret
.moved:
    mov byte [g_redraw], 1
    ret
.up:
    cmp byte [g_has_up], 0
    je .r
    jmp gui_go_up
.args:
    call gui_ftotal
    cmp [g_sel], ecx
    jae .notprog
    mov eax, [g_sel]
    call gui_entry
    cmp ecx, 2
    jne .notprog
    mov r14, rsi
    mov rdx, rsi
    call gui_ask_args
    jc .r
    mov rsi, r14
    call build_run
    call gui_exec
    jmp gui_after_run
.notprog:
    lea rax, [s_g_notprog]
    mov [g_msg], rax
    mov byte [g_redraw], 1
.r:
    ret

gui_progs_key:
    mov ebx, r12d
    lea rsi, [g_psel]
    lea rdi, [g_ptop]
    mov ecx, [g_pcount]
    mov edx, [g_plrows]
    call list_nav
    jc .moved
    cmp r13d, 13
    je .run
    cmp ebx, SC_RIGHT
    je .run
    mov eax, r13d
    or eax, 0x20
    cmp eax, 'a'
    je .args
    ret
.moved:
    mov byte [g_redraw], 1
    ret
.run:
    mov byte [g_args], 0
    jmp gui_run_prog
.args:
    cmp dword [g_pcount], 0
    je .r
    mov eax, [g_psel]
    imul rdx, rax, G_PENT
    add rdx, [g_progs]
    cmp byte [rdx + G_PKIND], PK_PROG
    jne gui_run_prog
    mov eax, [rdx + 264]
    add rdx, rax
    call gui_ask_args
    jc .r
    jmp gui_run_prog
.r:
    ret

; Open the selected file-list row
gui_open_sel:
    call gui_ftotal
    mov eax, [g_sel]
    cmp eax, ecx
    jae .r
    call gui_entry
    cmp ecx, 3
    je gui_go_up
    test ecx, ecx
    jz .dir
    cmp ecx, 2
    je .prog
    call ks_scheme_ext          ; (RSI = the entry's name)
    je ks_gui_entry.file
    jmp gui_view_open
.dir:
    lea rdi, [cwd_path]
    xor edx, edx
.len:
    cmp byte [rdi + rdx], 0
    je .lend
    inc edx
    jmp .len
.lend:
    xor ecx, ecx
.nlen:
    cmp byte [rsi + rcx], 0
    je .nlend
    inc ecx
    jmp .nlen
.nlend:
    lea eax, [edx + ecx + 2]
    cmp eax, PATH_MAX
    jae .long
    mov byte [rdi + rdx], '/'
    inc edx
.cp:
    mov al, [rsi]
    mov [rdi + rdx], al
    inc rsi
    inc edx
    test al, al
    jnz .cp
    call gui_load_dir
    mov byte [g_redraw], 1
.r:
    ret
.long:
    lea rax, [s_g_toolong]
    mov [g_msg], rax
    mov byte [g_redraw], 1
    ret
.prog:
    mov byte [g_args], 0
    call build_run
    call gui_exec
    jmp gui_after_run

; Go to the parent folder and select the folder we came from
gui_go_up:
    lea rsi, [cwd_path]
    xor ecx, ecx
    mov edx, -1
.l:
    mov al, [rsi + rcx]
    test al, al
    jz .e
    cmp al, '/'
    jne .n
    mov edx, ecx
.n:
    inc ecx
    jmp .l
.e:
    test edx, edx
    js .r
    lea r8, [rsi + rdx + 1]
    lea rdi, [g_want]
.cp:
    mov al, [r8]
    mov [rdi], al
    inc r8
    inc rdi
    test al, al
    jnz .cp
    mov byte [rsi + rdx], 0
    call gui_load_dir
    call gui_ftotal
    mov r14d, ecx
    xor r15d, r15d
.find:
    cmp r15d, r14d
    jae .done
    mov eax, r15d
    call gui_entry
    test rsi, rsi
    jz .next
    lea rdi, [g_want]
    call str_icmp
    je .found
.next:
    inc r15d
    jmp .find
.found:
    mov [g_sel], r15d
    lea rsi, [g_sel]
    lea rdi, [g_top]
    mov ecx, r14d
    mov edx, [g_flrows]
    call clamp_sel
.done:
    mov byte [g_redraw], 1
.r:
    ret

; ---- mouse (UEFI Simple Pointer) -------------------------------------------------

gui_mouse:
    SAVE
    mov rcx, [g_ptr]
    test rcx, rcx
    jz .done
    lea rdx, [g_pstate]
    EFI [rcx + 8]               ; GetState
    test rax, rax
    jnz .done
    mov rcx, [g_ptr]
    mov rcx, [rcx + 24]         ; Mode
    movsxd rax, dword [g_pstate]
    mov r8, [rcx]               ; ResolutionX
    call .scale
    add eax, [g_mx]
    mov edx, [fb_w]
    call .clamp
    mov r12d, eax
    movsxd rax, dword [g_pstate + 4]
    mov rcx, [g_ptr]
    mov rcx, [rcx + 24]
    mov r8, [rcx + 8]           ; ResolutionY
    call .scale
    add eax, [g_my]
    mov edx, [fb_h]
    call .clamp
    mov r13d, eax
    cmp r12d, [g_mx]
    jne .moved
    cmp r13d, [g_my]
    je .buttons
.moved:
    call cursor_erase
    mov [g_mx], r12d
    mov [g_my], r13d
    call cursor_draw
.buttons:
    mov al, [g_pstate + 12]     ; LeftButton
    mov dl, [g_mbtn]
    mov [g_mbtn], al
    cmp al, dl
    je .done
    test al, al
    jz .done
    mov eax, [g_mx]
    mov ebx, [g_my]
    call gui_click
.done:
    RESTORE
    ret
.scale:                         ; RAX counts, R8 counts per mm -> pixels
    test r8, r8
    jz .s_ret
    test rax, rax
    jz .s_ret
    push rdx
    push rbx
    mov rbx, rax
    imul rax, rax, 16
    cqo
    idiv r8
    test rax, rax
    jnz .s_pop
    mov rax, rbx                ; at least one pixel
    sar rax, 63
    or rax, 1
.s_pop:
    pop rbx
    pop rdx
.s_ret:
    ret
.clamp:                         ; EAX into 0 .. EDX - 1
    test eax, eax
    jns .c1
    xor eax, eax
.c1:
    cmp eax, edx
    jl .c2
    lea eax, [edx - 1]
.c2:
    ret

; EAX, EBX = click position
gui_click:
    cmp byte [g_view], 0
    jne .r
    mov ecx, [g_fx]             ; file manager?
    cmp eax, ecx
    jb .progs
    add ecx, [g_fw]
    cmp eax, ecx
    jae .progs
    mov ecx, [g_fy]
    cmp ebx, ecx
    jb .r
    add ecx, [g_fh]
    cmp ebx, ecx
    jae .r
    mov dl, [g_focus]
    mov byte [g_focus], 0
    mov byte [g_redraw], 1
    sub ebx, [g_fly]
    jb .r
    mov eax, ebx
    xor edx, edx
    mov ecx, G_ROW
    div ecx
    cmp eax, [g_flrows]
    jae .r
    add eax, [g_top]
    call gui_ftotal
    cmp eax, ecx
    jae .r
    cmp eax, [g_sel]
    mov [g_sel], eax
    jne .r
    jmp gui_open_sel
.progs:
    mov ecx, [g_px]
    cmp eax, ecx
    jb .r
    add ecx, [g_pw]
    cmp eax, ecx
    jae .r
    mov ecx, [g_py]
    cmp ebx, ecx
    jb .r
    add ecx, [g_ph]
    cmp ebx, ecx
    jae .r
    mov byte [g_focus], 1
    mov byte [g_redraw], 1
    sub ebx, [g_ply]
    jb .r
    mov eax, ebx
    xor edx, edx
    mov ecx, G_PROW
    div ecx
    cmp eax, [g_plrows]
    jae .r
    add eax, [g_ptop]
    cmp eax, [g_pcount]
    jae .r
    cmp eax, [g_psel]
    mov [g_psel], eax
    jne .r
    mov byte [g_args], 0
    jmp gui_run_prog
.r:
    ret

; Draw the pointer straight onto the screen (not the back buffer), so
; erasing it is just copying the back buffer over it again
cursor_draw:
    cmp qword [g_ptr], 0
    je .ret
    SAVE
    xor r9d, r9d
.row:
    cmp r9d, CUR_H
    jae .done
    mov ebx, [g_my]
    add ebx, r9d
    cmp ebx, [fb_h]
    jae .done
    imul esi, r9d, CUR_W
    lea rax, [cursor_bits]
    add rsi, rax
    xor r8d, r8d
.col:
    cmp r8d, CUR_W
    jae .next
    mov eax, [g_mx]
    add eax, r8d
    cmp eax, [fb_w]
    jae .next
    movzx edx, byte [rsi + r8]
    test edx, edx
    jz .skip
    push rax
    mov eax, 0x1A1208
    cmp edx, 1
    je .c
    mov eax, C_BRASS
.c:
    call conv
    mov ecx, eax
    pop rax
    call pixel_addr
    sub rdi, [back]
    add rdi, [fb_addr]
    mov [rdi], ecx
.skip:
    inc r8d
    jmp .col
.next:
    inc r9d
    jmp .row
.done:
    RESTORE
.ret:
    ret

cursor_erase:
    cmp qword [g_ptr], 0
    je .ret
    SAVE
    mov eax, [g_mx]
    mov ebx, [g_my]
    mov ecx, CUR_W
    mov edx, CUR_H
    call end_draw
    RESTORE
.ret:
    ret

    align 0x1000, db 0
; =============================================================================
;  Kaleidoscope schemes, part 1: memory, big-endian helpers, decompressors
;
;  Kaleidoscope (Mac OS 7-9) schemes are classic Mac resource forks. They
;  were shared as StuffIt archives (.sit), often BinHex-encoded (.hqx) or in
;  MacBinary (.bin). AsmOS unpacks them itself:
;    * StuffIt 1.5-4 ("SIT!") and StuffIt 5 archives
;    * method 13 (LZ77 + Huffman, used by StuffIt 1.5-4) and method 15
;      ("Arsenic": arithmetic coding, Burrows-Wheeler, move-to-front)
;    * BinHex 4.0, MacBinary, AppleSingle/AppleDouble, plain resource forks
; =============================================================================

KS_WS_SIZE   equ 128 * 1024         ; decoder workspace (allocated once)
KS_POOL_SIZE equ 6 * 1024 * 1024    ; decoded images of the current scheme
KS_MAX_FILE  equ 32 * 1024 * 1024   ; biggest scheme file we read

; workspace layout
WS_MODELS    equ 0                  ; 9 arithmetic models, AR_MSTRIDE each
AR_MSTRIDE   equ 1056               ; first, nsym, inc, limit, total, pad, freq[256]
WS_MTF       equ 9 * AR_MSTRIDE     ; 256 bytes
WS_CNT       equ WS_MTF + 256       ; 256 dwords
WS_CUM       equ WS_CNT + 1024      ; 256 dwords
WS_LEN       equ WS_CUM + 1024      ; 512 bytes of code lengths
WS_CODES     equ WS_LEN + 512       ; 3 canonical codes, LZ_CSTRIDE each
LZ_CSTRIDE   equ 132 + 2 * 324      ; count[33] dwords, symbols[324] words
WS_PAL       equ WS_CODES + 3 * LZ_CSTRIDE   ; 256 dwords
WS_SEGS      equ WS_PAL + 1024      ; 64 segments x 16 bytes
WS_ROWMAP    equ WS_SEGS + 1024     ; MAX_H + 64 dwords
WS_COLT      equ WS_ROWMAP + 4 * (MAX_H + 64)
WS_COLM      equ WS_COLT + 4 * (MAX_W + 64)
WS_COLB      equ WS_COLM + 4 * (MAX_W + 64)
WS_END       equ WS_COLB + 4 * (MAX_W + 64)
%if WS_END > KS_WS_SIZE
%error "Kaleidoscope workspace too small"
%endif

; Big-endian loads: %1 = 32-bit register, %2 = memory operand
%macro BE32 2
    mov %1, %2
    bswap %1
%endmacro
%macro BE16 2
    movzx %1, word %2
    bswap %1
    shr %1, 16
%endmacro
%macro BE16S 2
    movzx %1, word %2
    bswap %1
    sar %1, 16
%endmacro

; RCX = bytes -> RAX = zeroed pages, or 0
ks_alloc:
    push rcx
    push rdx
    push rdi
    push r8
    push r9
    push r10
    push r11
    mov r8, rcx
    add r8, 4095
    shr r8, 12
    push r8
    xor ecx, ecx                ; AllocateAnyPages
    mov edx, 2                  ; EfiLoaderData
    lea r9, [tmp_ptr]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    pop rcx
    test rax, rax
    jnz .fail
    mov rdi, [tmp_ptr]
    push rdi
    shl rcx, 9                  ; pages * 4096 / 8
    xor eax, eax
    rep stosq
    pop rax
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rdx
    pop rcx
    ret

; RAX = pages from ks_alloc (or 0), RCX = the same byte count
ks_free:
    test rax, rax
    jz .ret
    SAVE
    mov rdx, rcx
    add rdx, 4095
    shr rdx, 12
    mov rcx, rax
    mov rax, [bs]
    EFI [rax + BS_FREE_PAGES]
    RESTORE
.ret:
    ret

; -> CF=1 if the workspace could not be allocated
ks_need_ws:
    cmp qword [ks_ws], 0
    jne .ok
    push rax
    push rcx
    mov ecx, KS_WS_SIZE
    call ks_alloc
    mov [ks_ws], rax
    test rax, rax
    pop rcx
    pop rax
    jnz .ok
    stc
    ret
.ok:
    clc
    ret

; ---- method 15: Arsenic -----------------------------------------------------

AR_BITS equ 26
AR_ONE  equ 1 << (AR_BITS - 1)
AR_HALF equ 1 << (AR_BITS - 2)

; -> EAX = next input bit, most significant first (0 past the end)
ar_getbit:
    push rcx
    push rdx
    mov rdx, [ar_pos]
    mov rcx, rdx
    shr rdx, 3
    xor eax, eax
    cmp rdx, [ar_len]
    jae .end
    add rdx, [ar_in]
    movzx eax, byte [rdx]
    and ecx, 7
    xor ecx, 7
    shr eax, cl
    and eax, 1
.end:
    inc qword [ar_pos]
    pop rdx
    pop rcx
    ret

; RDI = model, EAX = first symbol, EBX = last, ECX = increment, EDX = limit
ar_model_init:
    mov [rdi], eax
    sub ebx, eax
    inc ebx
    mov [rdi + 4], ebx
    mov [rdi + 8], ecx
    mov [rdi + 12], edx
; RDI = model: every frequency back to the increment
ar_model_reset:
    push rax
    push rcx
    mov eax, [rdi + 8]
    mov ecx, [rdi + 4]
    imul eax, ecx
    mov [rdi + 16], eax
    mov eax, [rdi + 8]
.l:
    mov [rdi + 32 + rcx * 4 - 4], eax
    loop .l
    pop rcx
    pop rax
    ret

; RDI = model -> EAX = decoded symbol
ar_sym:
    push rbx
    push rcx
    push rdx
    push rsi
    push r8
    push r9
    mov eax, [ar_range]
    xor edx, edx
    div dword [rdi + 16]
    mov r8d, eax                ; range / total
    mov eax, [ar_code]
    xor edx, edx
    div r8d
    mov r9d, eax                ; target frequency
    xor ecx, ecx                ; symbol index
    xor ebx, ebx                ; cumulative frequency
    mov esi, [rdi + 4]
    dec esi
.find:
    cmp ecx, esi
    jae .found
    mov edx, ebx
    add edx, [rdi + 32 + rcx * 4]
    cmp edx, r9d
    ja .found
    mov ebx, edx
    inc ecx
    jmp .find
.found:
    mov eax, r8d
    imul eax, ebx
    sub [ar_code], eax
    cmp ecx, esi
    jne .mid
    sub [ar_range], eax
    jmp .norm
.mid:
    mov eax, [rdi + 32 + rcx * 4]
    imul eax, r8d
    mov [ar_range], eax
.norm:
    cmp dword [ar_range], AR_HALF
    ja .update
    shl dword [ar_range], 1
    call ar_getbit
    mov edx, [ar_code]
    add edx, edx
    or edx, eax
    mov [ar_code], edx
    jmp .norm
.update:
    mov eax, [rdi + 8]
    add [rdi + 32 + rcx * 4], eax
    add [rdi + 16], eax
    mov eax, [rdi + 16]
    cmp eax, [rdi + 12]
    jbe .ret
    xor ebx, ebx                ; halve every frequency
    xor edx, edx
.half:
    cmp edx, [rdi + 4]
    jae .halved
    mov eax, [rdi + 32 + rdx * 4]
    inc eax
    shr eax, 1
    mov [rdi + 32 + rdx * 4], eax
    add ebx, eax
    inc edx
    jmp .half
.halved:
    mov [rdi + 16], ebx
.ret:
    mov eax, ecx
    add eax, [rdi]
    pop r9
    pop r8
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; RDI = model, ECX = bits -> EAX = that many symbols as a number, low bit first
ar_bitstr:
    push rbx
    push rcx
    push rdx
    xor ebx, ebx
    xor edx, edx
.l:
    cmp edx, ecx
    jae .d
    call ar_sym
    test eax, eax
    jz .z
    bts ebx, edx
.z:
    inc edx
    jmp .l
.d:
    mov eax, ebx
    pop rdx
    pop rcx
    pop rbx
    ret

; RSI = compressed data, RCX = its length, RDI = output, RDX = output length.
; CF=1 if the data is damaged or ends early.
ar_decompress:
    SAVE
    call ks_need_ws
    jc .fail_nows
    mov [ar_in], rsi
    mov [ar_len], rcx
    mov qword [ar_pos], 0
    mov [ar_out], rdi
    mov [ar_outlen], rdx
    mov qword [ar_done], 0
    mov qword [ar_block], 0
    mov r15, [ks_ws]
    lea rdi, [r15 + WS_MODELS]              ; the initial model
    xor eax, eax
    mov ebx, 1
    mov ecx, 1
    mov edx, 256
    call ar_model_init
    add rdi, AR_MSTRIDE                     ; the selector model
    xor eax, eax
    mov ebx, 10
    mov ecx, 8
    mov edx, 1024
    call ar_model_init
    lea rsi, [ar_mtf_models]                ; seven move-to-front models
.mi:
    add rdi, AR_MSTRIDE
    movzx eax, byte [rsi]
    movzx ebx, byte [rsi + 1]
    cmp ebx, 0
    jne .mi1
    mov ebx, 255
.mi1:
    movzx ecx, byte [rsi + 2]
    mov edx, 1024
    call ar_model_init
    add rsi, 3
    lea rax, [r15 + WS_MODELS + 8 * AR_MSTRIDE]
    cmp rdi, rax
    jb .mi
    mov dword [ar_range], AR_ONE
    xor ebx, ebx                ; the code register: 26 bits
    mov ecx, AR_BITS
.cb:
    call ar_getbit
    add ebx, ebx
    or ebx, eax
    loop .cb
    mov [ar_code], ebx
    lea rdi, [r15 + WS_MODELS]
    mov ecx, 8
    call ar_bitstr
    cmp eax, 'A'
    jne .fail
    call ar_bitstr
    cmp eax, 's'
    jne .fail
    mov ecx, 4
    call ar_bitstr
    add eax, 9
    mov [ar_bbits], eax
    mov ecx, eax
    mov eax, 1
    shl eax, cl
    mov [ar_bsize], rax
    lea rcx, [rax * 4 + rax]    ; the block and its transform (4 bytes each)
    mov [ar_balloc], rcx
    call ks_alloc
    test rax, rax
    jz .fail
    mov [ar_block], rax
    add rax, [ar_bsize]
    mov [ar_trans], rax

.next_block:
    lea rdi, [r15 + WS_MODELS + AR_MSTRIDE]   ; fresh selector and MTF models
    mov ecx, 8
.rs:
    call ar_model_reset
    add rdi, AR_MSTRIDE
    loop .rs
    lea rdi, [r15 + WS_MODELS]
    call ar_sym                 ; end of the stream?
    test eax, eax
    jnz .finished
    call ar_sym
    mov [ar_rand], al
    mov ecx, [ar_bbits]
    call ar_bitstr
    mov r14d, eax               ; transform index
    xor eax, eax                ; move-to-front table 0..255
.mt:
    mov [r15 + WS_MTF + rax], al
    inc eax
    cmp eax, 256
    jb .mt
    xor r12d, r12d              ; bytes in the block
    mov r13, [ar_block]
.sel:
    lea rdi, [r15 + WS_MODELS + AR_MSTRIDE]
    call ar_sym
    cmp eax, 2
    jae .not_zero
    mov ebx, 1                  ; zero run: a bijective base-2 count
    xor edx, edx
.zr:
    cmp eax, 0
    jne .z1
    add edx, ebx
    jmp .z2
.z1:
    lea edx, [edx + ebx * 2]
.z2:
    cmp edx, [ar_bsize]
    ja .fail
    add ebx, ebx
    call ar_sym
    cmp eax, 2
    jb .zr
    lea ecx, [r12d + edx]
    cmp rcx, [ar_bsize]
    ja .fail
    mov cl, [r15 + WS_MTF]      ; the front byte, repeated
.zf:
    test edx, edx
    jz .not_zero
    mov [r13 + r12], cl
    inc r12d
    dec edx
    jmp .zf
.not_zero:
    cmp eax, 10
    je .block_done
    mov ecx, 1
    cmp eax, 2
    je .have
    lea rdi, [r15 + WS_MODELS + AR_MSTRIDE]
    sub eax, 3
    imul eax, eax, AR_MSTRIDE
    lea rdi, [rdi + rax + AR_MSTRIDE]
    call ar_sym
    mov ecx, eax
.have:
    cmp r12, [ar_bsize]
    jae .fail
    movzx eax, byte [r15 + WS_MTF + rcx]   ; move to front
.mv:
    test ecx, ecx
    jz .mvd
    mov dl, [r15 + WS_MTF + rcx - 1]
    mov [r15 + WS_MTF + rcx], dl
    dec ecx
    jmp .mv
.mvd:
    mov [r15 + WS_MTF], al
    mov [r13 + r12], al
    inc r12d
    jmp .sel

.block_done:
    cmp r14d, r12d
    jae .fail
    lea rdi, [r15 + WS_CNT]     ; inverse Burrows-Wheeler transform
    xor eax, eax
    mov ecx, 256
    rep stosd
    xor ecx, ecx
.c1:
    cmp ecx, r12d
    jae .c2
    movzx eax, byte [r13 + rcx]
    inc dword [r15 + WS_CNT + rax * 4]
    inc ecx
    jmp .c1
.c2:
    xor eax, eax
    xor edx, edx
.c3:
    mov [r15 + WS_CUM + rax * 4], edx
    add edx, [r15 + WS_CNT + rax * 4]
    mov dword [r15 + WS_CNT + rax * 4], 0
    inc eax
    cmp eax, 256
    jb .c3
    mov rdi, [ar_trans]
    xor ecx, ecx
.c4:
    cmp ecx, r12d
    jae .emit
    movzx eax, byte [r13 + rcx]
    mov edx, [r15 + WS_CUM + rax * 4]
    add edx, [r15 + WS_CNT + rax * 4]
    inc dword [r15 + WS_CNT + rax * 4]
    mov [rdi + rdx * 4], ecx
    inc ecx
    jmp .c4

.emit:                          ; walk the transform, undo the run lengths
    mov r8, [ar_out]
    mov r9, [ar_done]
    mov r10, [ar_outlen]
    mov r11, [ar_trans]
    mov ebx, 0x100              ; last byte (none yet)
    xor esi, esi                ; repeat count of the last byte
    xor ecx, ecx                ; position in the block
    xor ebp, ebp                ; randomisation index
    movzx edi, word [ars_rand]  ; next randomised position
.e:
    cmp ecx, r12d
    jae .e_done
    cmp r9, r10
    jae .e_done
    mov r14d, [r11 + r14 * 4]
    movzx eax, byte [r13 + r14]
    cmp byte [ar_rand], 0
    je .nr
    cmp ecx, edi
    jne .nr
    xor eax, 1
    inc ebp
    and ebp, 255
    lea rdx, [ars_rand]
    movzx edx, word [rdx + rbp * 2]
    add edi, edx
.nr:
    inc ecx
    cmp esi, 4
    jne .lit
    xor esi, esi                ; after four equal bytes: a repeat count
.rep:
    test eax, eax
    jz .e
    cmp r9, r10
    jae .e_done
    mov [r8 + r9], bl
    inc r9
    dec eax
    jmp .rep
.lit:
    cmp eax, ebx
    je .same
    mov esi, 1
    mov ebx, eax
    jmp .out
.same:
    inc esi
.out:
    mov [r8 + r9], al
    inc r9
    jmp .e
.e_done:
    mov [ar_done], r9
    cmp r9, r10
    jb .next_block
.finished:
    mov rax, [ar_done]
    cmp rax, [ar_outlen]
    jne .fail
    call .free
    RESTORE
    clc
    ret
.fail:
    call .free
.fail_nows:
    RESTORE
    stc
    ret
.free:
    mov rax, [ar_block]
    mov rcx, [ar_balloc]
    call ks_free
    mov qword [ar_block], 0
    ret

; ---- method 13: LZ77 with Huffman codes --------------------------------------

; -> EAX = next input bit, least significant first (0 past the end)
lz_bit:
    push rcx
    push rdx
    mov rdx, [lz_pos]
    mov rcx, rdx
    shr rdx, 3
    xor eax, eax
    cmp rdx, [lz_len]
    jae .end
    add rdx, [lz_in]
    movzx eax, byte [rdx]
    and ecx, 7
    shr eax, cl
    and eax, 1
.end:
    inc qword [lz_pos]
    pop rdx
    pop rcx
    ret

; ECX = n -> EAX = n bits, the first one lowest
lz_bits:
    push rbx
    push rdx
    xor ebx, ebx
    xor edx, edx
.l:
    cmp edx, ecx
    jae .d
    call lz_bit
    test eax, eax
    jz .z
    bts ebx, edx
.z:
    inc edx
    jmp .l
.d:
    mov eax, ebx
    pop rdx
    pop rbx
    ret

; RSI = code lengths (signed bytes), ECX = symbols, RDI = canonical code.
; Shorter codes come first, then lower symbols ("shortest code is zeros").
lz_build:
    SAVE
    push rdi
    xor eax, eax
    mov edx, ecx
    mov ecx, 33
    rep stosd
    pop rdi
    lea r8, [rdi + 132]         ; symbols
    mov ebx, 1                  ; length
.len:
    cmp ebx, 32
    ja .done
    xor ecx, ecx
.sym:
    cmp ecx, edx
    jae .next
    movsx eax, byte [rsi + rcx]
    cmp eax, ebx
    jne .s
    mov [r8], cx
    add r8, 2
    inc dword [rdi + rbx * 4]
.s:
    inc ecx
    jmp .sym
.next:
    inc ebx
    jmp .len
.done:
    RESTORE
    ret

; RDI = canonical code -> EAX = symbol, CF=1 if the bits match no code
lz_decode:
    push rbx
    push rcx
    push rdx
    push rsi
    xor ebx, ebx                ; code
    xor edx, edx                ; first code of this length
    xor esi, esi                ; index of its first symbol
    mov ecx, 1
.l:
    call lz_bit
    or ebx, eax
    mov eax, ebx
    sub eax, edx
    cmp eax, [rdi + rcx * 4]
    jb .hit
    add esi, [rdi + rcx * 4]
    add edx, [rdi + rcx * 4]
    add edx, edx
    add ebx, ebx
    inc ecx
    cmp ecx, 32
    jbe .l
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    stc
    ret
.hit:
    add eax, esi
    movzx eax, word [rdi + 132 + rax * 2]
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    clc
    ret

; -> EAX = symbol of the meta code (the code that sends code lengths)
lz_meta:
    push rbx
    push rcx
    push rdx
    push rsi
    xor ebx, ebx
    mov ecx, 1
.bit:
    call lz_bit
    lea edx, [ecx - 1]
    shl eax, cl
    shr eax, 1
    or ebx, eax
    xor edx, edx
.scan:
    lea rsi, [sit13_metalen]
    movzx eax, byte [rsi + rdx]
    cmp eax, ecx
    jne .no
    lea rsi, [sit13_meta]
    movzx eax, word [rsi + rdx * 2]
    cmp eax, ebx
    je .hit
.no:
    inc edx
    cmp edx, 37
    jb .scan
    inc ecx
    cmp ecx, 12
    jbe .bit
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    stc
    ret
.hit:
    mov eax, edx
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    clc
    ret

; ECX = symbols, RDI = canonical code to fill: read its lengths from the
; stream with the meta code. CF=1 on bad data.
lz_read_code:
    SAVE
    mov r12d, ecx
    mov r13, rdi
    mov r14, [ks_ws]
    lea rdi, [r14 + WS_LEN]
    xor eax, eax
    mov ecx, 512 / 8
    rep stosq
    lea r14, [r14 + WS_LEN]
    xor ebx, ebx                ; current length
    xor r15d, r15d              ; symbol
.l:
    cmp r15d, r12d
    jae .build
    call lz_meta
    jc .fail
    cmp eax, 31
    jne .n31
    mov ebx, -1
    jmp .store
.n31:
    cmp eax, 32
    jne .n32
    inc ebx
    jmp .store
.n32:
    cmp eax, 33
    jne .n33
    dec ebx
    jmp .store
.n33:
    cmp eax, 34
    jne .n34
    call lz_bit
    test eax, eax
    jz .store
    mov ecx, 1
    jmp .fill
.n34:
    cmp eax, 35
    jne .n35
    mov ecx, 3
    call lz_bits
    lea ecx, [eax + 2]
    jmp .fill
.n35:
    cmp eax, 36
    jne .n36
    mov ecx, 6
    call lz_bits
    lea ecx, [eax + 10]
    jmp .fill
.n36:
    lea ebx, [eax + 1]
    jmp .store
.fill:
    cmp r15d, 480
    jae .fail
    mov [r14 + r15], bl
    inc r15d
    loop .fill
.store:
    cmp r15d, 480
    jae .fail
    mov [r14 + r15], bl
    inc r15d
    jmp .l
.build:
    mov rsi, r14
    mov ecx, r12d
    mov rdi, r13
    call lz_build
    RESTORE
    clc
    ret
.fail:
    RESTORE
    stc
    ret

; RSI = compressed data, RCX = its length, RDI = output, RDX = output length.
; CF=1 if the data is damaged or ends early.
lz_decompress:
    SAVE
    call ks_need_ws
    jc .fail
    test rcx, rcx
    jz .fail
    mov [lz_in], rsi
    mov [lz_len], rcx
    mov qword [lz_pos], 8
    mov r8, rdi                 ; output
    mov r9, rdx                 ; output length
    movzx ebx, byte [rsi]       ; table selector
    mov r15, [ks_ws]
    lea r12, [r15 + WS_CODES]                   ; literal/length code 1
    lea r13, [r15 + WS_CODES + LZ_CSTRIDE]      ; code 2 (after a match)
    lea r14, [r15 + WS_CODES + 2 * LZ_CSTRIDE]  ; offset code
    mov eax, ebx
    shr eax, 4
    jnz .fixed
    mov ecx, 321
    mov rdi, r12
    call lz_read_code
    jc .fail
    test ebx, 8
    jz .own2
    mov r13, r12
    jmp .offs
.own2:
    mov ecx, 321
    mov rdi, r13
    call lz_read_code
    jc .fail
.offs:
    mov ecx, ebx
    and ecx, 7
    add ecx, 10
    mov rdi, r14
    call lz_read_code
    jc .fail
    jmp .codes_ok
.fixed:
    cmp eax, 5
    ja .fail
    dec eax
    shl eax, 4
    lea rbx, [sit13_sets]
    add rbx, rax
    lea r10, [img_base]
    mov esi, [rbx]
    add rsi, r10
    mov ecx, 321
    mov rdi, r12
    call lz_build
    mov esi, [rbx + 4]
    add rsi, r10
    mov rdi, r13
    call lz_build
    mov esi, [rbx + 8]
    add rsi, r10
    mov ecx, [rbx + 12]
    mov rdi, r14
    call lz_build
.codes_ok:
    xor r10d, r10d              ; output position
    mov r11, r12                ; current literal/length code
.loop:
    cmp r10, r9
    jae .done
    mov rdi, r11
    call lz_decode
    jc .fail
    cmp eax, 0x100
    jae .match
    mov [r8 + r10], al
    inc r10
    mov r11, r12
    jmp .loop
.match:
    mov r11, r13
    cmp eax, 0x13E
    jae .long
    lea ebp, [eax - 0x100 + 3]
    jmp .offset
.long:
    jne .l15
    mov ecx, 10
    call lz_bits
    lea ebp, [eax + 65]
    jmp .offset
.l15:
    cmp eax, 0x13F
    jne .done                   ; end of stream
    mov ecx, 15
    call lz_bits
    lea ebp, [eax + 65]
.offset:
    mov rdi, r14
    call lz_decode
    jc .fail
    mov edx, 1
    cmp eax, 0
    je .copy
    mov edx, 2
    cmp eax, 1
    je .copy
    cmp eax, 24
    ja .fail
    lea ecx, [eax - 1]
    mov edx, 1
    shl edx, cl
    call lz_bits
    lea edx, [edx + eax + 1]
.copy:                          ; EBP bytes from EDX back (zeros before the start)
    test ebp, ebp
    jz .loop
    cmp r10, r9
    jae .done
    xor eax, eax
    cmp r10, rdx
    jb .put
    mov rax, r10
    sub rax, rdx
    mov al, [r8 + rax]
.put:
    mov [r8 + r10], al
    inc r10
    dec ebp
    jmp .copy
.done:
    cmp r10, r9
    jne .fail
    RESTORE
    clc
    ret
.fail:
    RESTORE
    stc
    ret

; =============================================================================
;  Kaleidoscope schemes, part 2: archives and other wrappers, resource forks,
;  colour icons and pixel patterns
; =============================================================================

; RSI = data, RCX = length -> CF=1 unless it is a plausible resource fork
ks_is_fork:
    push rax
    push rbx
    cmp rcx, 30
    jb .no
    BE32 eax, [rsi]             ; data offset
    BE32 ebx, [rsi + 4]         ; map offset
    cmp eax, 16
    jb .no
    cmp ebx, 16
    jb .no
    push rax
    BE32 eax, [rsi + 8]         ; data length
    pop rdx
    add rax, rdx
    cmp rax, rcx
    ja .no
    BE32 eax, [rsi + 12]        ; map length
    cmp eax, 28
    jb .no
    add rax, rbx
    cmp rax, rcx
    ja .no
    pop rbx
    pop rax
    clc
    ret
.no:
    pop rbx
    pop rax
    stc
    ret

; Remember an entry's name (Mac Roman, ECX bytes at RSI) as plain ASCII
ks_set_name:
    push rax
    push rcx
    push rsi
    push rdi
    lea rdi, [ks_name]
    cmp ecx, 63
    jbe .l
    mov ecx, 63
.l:
    test ecx, ecx
    jz .d
    lodsb
    cmp al, 32
    jb .q
    cmp al, 127
    jb .p
.q:
    mov al, '?'
    cmp byte [rsi - 1], 0xA5    ; bullet
    jne .p
    mov al, '*'
.p:
    stosb
    dec ecx
    jmp .l
.d:
    mov byte [rdi], 0
    pop rdi
    pop rsi
    pop rcx
    pop rax
    ret

; A scheme found inside an archive: RSI = compressed fork, RCX = its length,
; EAX = method, EDX = unpacked length, R8 = name, R9D = name length.
; Counts it, and keeps it if it is the one asked for (ks_want).
ks_found:
    push rax
    mov eax, [ks_nfound]
    cmp eax, [ks_want]
    pop rax
    jne .count
    mov [ks_src], rsi
    mov [ks_srclen], rcx
    mov [ks_method], eax
    mov [ks_outlen], edx
    push rcx
    push rsi
    mov rsi, r8
    mov ecx, r9d
    call ks_set_name
    pop rsi
    pop rcx
    mov byte [ks_have_src], 1
.count:
    inc dword [ks_nfound]
    ret

; StuffIt 1.5-4 archive at RSI, RCX bytes: find the schemes in it
ks_scan_sit1:
    SAVE
    mov r12, rsi
    lea r13, [rsi + rcx]
    lea rbx, [rsi + 22]
.e:
    lea rax, [rbx + 112]
    cmp rax, r13
    ja .done
    movzx eax, byte [rbx]       ; resource fork method
    movzx edx, byte [rbx + 1]   ; data fork method
    mov ecx, eax
    and ecx, 0xF0
    cmp ecx, 0x20               ; 32/33 = folder start/end
    je .folder
    mov ecx, edx
    and ecx, 0xF0
    cmp ecx, 0x20
    jne .file
.folder:
    add rbx, 112
    jmp .e
.file:
    BE32 r10d, [rbx + 92]       ; packed resource fork
    BE32 r11d, [rbx + 96]       ; packed data fork
    lea r14, [rbx + 112]
    lea r15, [r14 + r10]
    cmp r15, r13
    ja .done
    cmp dword [rbx + 66], 'Colr'
    jne .skip
    test eax, 0x10              ; encrypted
    jnz .skip
    BE32 edx, [rbx + 84]        ; resource fork length
    test edx, edx
    jz .skip
    and eax, 0x0F
    mov rsi, r14
    mov ecx, r10d
    lea r8, [rbx + 3]
    movzx r9d, byte [rbx + 2]
    call ks_found
.skip:
    add r15, r11
    jc .done
    mov rbx, r15
    jmp .e
.done:
    RESTORE
    ret

; StuffIt 5 archive at RSI, RCX bytes: find the schemes in it
ks_scan_sit5:
    SAVE
    mov r12, rsi
    lea r13, [rsi + rcx]
    mov rbx, rsi
.find:
    lea rax, [rbx + 64]
    cmp rax, r13
    ja .done
    cmp dword [rbx], 0xA5A5A5A5
    je .entry
    inc rbx
    jmp .find
.entry:
    movzx eax, byte [rbx + 9]   ; flags: 0x40 folder, 0x20 encrypted
    test eax, 0x60
    jnz .next
    BE16 eax, [rbx + 6]         ; header size
    lea r14, [rbx + rax]
    lea rax, [r14 + 64]
    cmp rax, r13
    ja .next
    BE16 ecx, [r14]             ; flags 2: bit 0 = has a resource fork
    test ecx, 1
    jz .next
    mov edx, [r14 + 4]          ; file type
    mov eax, 14 + 22
    cmp byte [rbx + 4], 1       ; version 1 headers are longer
    je .v
    mov eax, 14 + 18
.v:
    add r14, rax
    BE32 r10d, [r14]            ; resource fork length
    BE32 r11d, [r14 + 4]        ; packed length
    movzx eax, byte [r14 + 12]  ; method
    movzx ecx, byte [r14 + 13]  ; password data length
    lea r14, [r14 + 14 + rcx]
    lea r15, [r14 + r11]
    cmp r15, r13
    ja .next
    cmp edx, 'Colr'
    jne .skipdata
    test r10d, r10d
    jz .skipdata
    mov rsi, r14
    mov ecx, r11d
    mov edx, r10d
    lea r8, [rbx + 48]
    BE16 r9d, [rbx + 30]
    call ks_found
.skipdata:
    BE32 eax, [rbx + 38]        ; packed data fork follows
    add r15, rax
    jc .done
    cmp r15, r13
    ja .done
    mov rbx, r15
    jmp .find
.next:
    add rbx, 4
    jmp .find
.done:
    RESTORE
    ret

; BinHex 4.0 text at RSI, RCX bytes -> RSI = decoded bytes (a new buffer,
; remembered in ks_hqx so it is freed later), RCX = length. CF=1 if not BinHex.
ks_unbinhex:
    SAVE
    mov r12, rsi
    lea r13, [rsi + rcx]
    lea rdi, [s_ks_hqx]         ; "(This file must be converted with BinHex"
    mov rbx, rsi
.search:
    lea rax, [rbx + 40]
    cmp rax, r13
    ja .no
    mov rax, rbx
    sub rax, r12
    cmp rax, 4096               ; the tag must be near the start
    ja .no
    xor ecx, ecx
.cmp:
    mov al, [rdi + rcx]
    test al, al
    jz .tag
    cmp al, [rbx + rcx]
    jne .nomatch
    inc ecx
    jmp .cmp
.nomatch:
    inc rbx
    jmp .search
.tag:
    add rbx, rcx
.colon:
    cmp rbx, r13
    jae .no
    cmp byte [rbx], ':'
    je .start
    inc rbx
    jmp .colon
.start:
    inc rbx
    mov r14, rbx                ; first data character
    xor r15d, r15d              ; pass 0 counts, pass 1 writes
.pass:
    mov rbx, r14
    xor edi, edi                ; bit buffer
    xor ebp, ebp                ; bits in it
    xor r8, r8                  ; output length
    mov r9d, -1                 ; last byte (for runs)
    xor r10d, r10d              ; 1 after a 0x90 marker
.ch:
    cmp rbx, r13
    jae .no
    movzx eax, byte [rbx]
    inc rbx
    cmp al, ':'
    je .end
    cmp al, 32
    jbe .ch                     ; line breaks and spaces
    lea rdx, [hqx_chars]
    xor ecx, ecx
.lookup:
    cmp byte [rdx + rcx], al
    je .val
    inc ecx
    cmp ecx, 64
    jb .lookup
    jmp .no
.val:
    shl edi, 6
    or edi, ecx
    add ebp, 6
    cmp ebp, 8
    jb .ch
    sub ebp, 8
    mov ecx, ebp
    mov eax, edi
    shr eax, cl
    and eax, 0xFF
    mov edx, 1
    shl edx, cl
    dec edx
    and edi, edx
    test r10d, r10d             ; byte after the run marker: the count
    jz .notcount
    xor r10d, r10d
    test eax, eax
    jnz .run
    mov eax, 0x90               ; 0x90 0x00 = a literal 0x90
    jmp .emit
.run:
    dec eax                     ; the previous byte, count - 1 more times
    jz .ch
    cmp r9d, -1
    je .no
.rl:
    call .put
    dec eax
    jnz .rl
    jmp .ch
.notcount:
    cmp eax, 0x90
    jne .emit
    mov r10d, 1
    jmp .ch
.emit:
    mov r9d, eax
    call .put
    jmp .ch
.put:                           ; R9B -> output
    test r15d, r15d
    jz .cnt
    cmp r8, [ks_hqxlen]
    jae .cnt
    mov rdx, [ks_hqx]
    mov [rdx + r8], r9b
.cnt:
    inc r8
    ret
.end:
    test r15d, r15d
    jnz .ok
    test r8, r8
    jz .no
    mov rcx, r8
    mov [ks_hqxlen], rcx
    call ks_alloc
    test rax, rax
    jz .no
    mov [ks_hqx], rax
    mov r15d, 1
    jmp .pass
.ok:
    RESTORE
    mov rsi, [ks_hqx]
    mov rcx, [ks_hqxlen]
    clc
    ret
.no:
    RESTORE
    stc
    ret

; RSI = file contents, RCX = length, ks_want = which scheme (0 = first).
; Finds the scheme's resource fork and leaves it unpacked in ks_newfork
; (ks_newlen bytes). CF=1 with RAX = message if that fails.
ks_unwrap:
    SAVE
    mov dword [ks_nfound], 0
    mov byte [ks_have_src], 0
    mov qword [ks_hqx], 0
    mov qword [ks_newfork], 0
    mov r12d, 6                 ; wrappers inside wrappers, at most
.again:
    dec r12d
    jz .not_scheme
    cmp rcx, 128
    jb .raw
    cmp dword [rsi], 'SIT!'
    jne .not1
    cmp dword [rsi + 10], 'rLau'
    jne .not1
    call ks_scan_sit1
    jmp .archive
.not1:
    cmp dword [rsi], 'Stuf'
    jne .not5
    cmp dword [rsi + 4], 'fIt '
    jne .not5
    cmp dword [rsi + 8], '(c)1'
    jne .not5
    call ks_scan_sit5
    jmp .archive
.not5:
    BE32 eax, [rsi]             ; AppleSingle / AppleDouble
    cmp eax, 0x00051600
    je .apple
    cmp eax, 0x00051607
    je .apple
    cmp byte [rsi], 0           ; MacBinary
    jne .notmb
    movzx eax, byte [rsi + 1]
    test eax, eax
    jz .notmb
    cmp eax, 63
    ja .notmb
    cmp byte [rsi + 74], 0
    jne .notmb
    cmp byte [rsi + 82], 0
    jne .notmb
    BE32 r8d, [rsi + 83]        ; data fork length
    BE32 r9d, [rsi + 87]        ; resource fork length
    lea rax, [r8 + 127]
    and rax, -128
    lea rdx, [rax + 128]        ; resource fork offset
    lea rax, [rdx + r9]
    cmp rax, rcx
    ja .notmb
    lea rax, [r8 + 128]
    cmp rax, rcx
    ja .notmb
    push rsi
    push rcx
    lea r10, [rsi + 2]          ; its name
    movzx r11d, byte [rsi + 1]
    add rsi, rdx
    mov rcx, r9
    call ks_is_fork
    jc .mb_data
    add rsp, 16
    push rsi
    push rcx
    mov rsi, r10
    mov ecx, r11d
    call ks_set_name
    pop rcx
    pop rsi
    jmp .fork
.mb_data:
    pop rcx
    pop rsi
    test r8, r8
    jz .not_scheme
    add rsi, 128
    mov rcx, r8
    jmp .again
.notmb:
    call ks_unbinhex            ; BinHex: decode, then look inside
    jc .raw
    cmp rcx, 22
    jb .not_scheme
    movzx eax, byte [rsi]       ; name length
    lea rbx, [rsi + rax + 2]    ; type, creator, flags, lengths
    lea rdx, [rbx + 20]
    sub rdx, rsi
    cmp rdx, rcx
    ja .not_scheme
    BE32 r8d, [rbx + 10]        ; data fork length
    BE32 r9d, [rbx + 14]        ; resource fork length
    lea r10, [rbx + 20]         ; data fork
    lea r11, [r10 + r8 + 2]     ; resource fork
    lea rax, [r11 + r9]
    sub rax, rsi
    cmp rax, rcx
    ja .not_scheme
    push rsi
    push rcx
    lea r14, [rsi + 1]
    movzx r15d, byte [rsi]
    mov rsi, r11
    mov rcx, r9
    call ks_is_fork
    jc .hqx_data
    add rsp, 16
    push rsi
    push rcx
    mov rsi, r14
    mov ecx, r15d
    call ks_set_name
    pop rcx
    pop rsi
    jmp .fork
.hqx_data:
    pop rcx
    pop rsi
    mov rsi, r10
    mov rcx, r8
    jmp .again
.apple:
    BE16 r8d, [rsi + 24]        ; entries
    lea rbx, [rsi + 26]
    xor r9, r9                  ; resource fork entry
    xor r10, r10                ; data fork entry
.ae:
    test r8d, r8d
    jz .apple_done
    lea rax, [rbx + 12]
    sub rax, rsi
    cmp rax, rcx
    ja .not_scheme
    BE32 eax, [rbx]
    cmp eax, 2
    jne .a1
    mov r9, rbx
.a1:
    cmp eax, 1
    jne .a2
    mov r10, rbx
.a2:
    add rbx, 12
    dec r8d
    jmp .ae
.apple_done:
    test r9, r9
    jz .apple_df
    BE32 eax, [r9 + 4]
    BE32 edx, [r9 + 8]
    lea r11, [rax + rdx]
    cmp r11, rcx
    ja .not_scheme
    push rsi
    push rcx
    add rsi, rax
    mov rcx, rdx
    call ks_is_fork
    jc .apple_bad
    add rsp, 16
    jmp .fork
.apple_bad:
    pop rcx
    pop rsi
.apple_df:
    test r10, r10
    jz .not_scheme
    BE32 eax, [r10 + 4]
    BE32 edx, [r10 + 8]
    lea r11, [rax + rdx]
    cmp r11, rcx
    ja .not_scheme
    add rsi, rax
    mov rcx, rdx
    jmp .again
.raw:
    call ks_is_fork
    jc .not_scheme
.fork:                          ; RSI, RCX = a plain resource fork
    mov dword [ks_nfound], 1
    cmp dword [ks_want], 0
    jne .archive
    mov [ks_src], rsi
    mov [ks_srclen], rcx
    mov dword [ks_method], 0
    mov [ks_outlen], ecx
    mov byte [ks_have_src], 1
.archive:
    cmp byte [ks_have_src], 0
    jne .unpack
    cmp dword [ks_nfound], 0
    je .not_scheme
    mov dword [ks_want], 0      ; past the last one: back to the first
    call .free_hqx
    RESTORE
    jmp ks_unwrap
.unpack:
    mov ecx, [ks_outlen]
    cmp ecx, 30
    jb .damaged
    mov [ks_newlen], rcx
    call ks_alloc
    test rax, rax
    jz .nomem
    mov [ks_newfork], rax
    mov rdi, rax
    mov rsi, [ks_src]
    mov rcx, [ks_srclen]
    mov edx, [ks_outlen]
    mov eax, [ks_method]
    cmp eax, 0
    je .stored
    cmp eax, 13
    je .m13
    cmp eax, 15
    je .m15
    lea rax, [s_ks_method]
    jmp .fail
.stored:
    cmp rcx, rdx
    jb .damaged
    mov rcx, rdx
    rep movsb
    jmp .unpacked
.m13:
    call lz_decompress
    jc .damaged
    jmp .unpacked
.m15:
    call ar_decompress
    jc .damaged
.unpacked:
    mov rsi, [ks_newfork]
    mov rcx, [ks_newlen]
    call ks_is_fork
    jc .damaged
    call .free_hqx
    RESTORE
    clc
    ret
.damaged:
    lea rax, [s_ks_damaged]
    jmp .fail
.nomem:
    lea rax, [s_ks_nomem]
    jmp .fail
.not_scheme:
    lea rax, [s_ks_notscheme]
.fail:
    mov [ks_err], rax
    mov rax, [ks_newfork]
    mov rcx, [ks_newlen]
    call ks_free
    mov qword [ks_newfork], 0
    call .free_hqx
    RESTORE
    mov rax, [ks_err]
    stc
    ret
.free_hqx:
    mov rax, [ks_hqx]
    mov rcx, [ks_hqxlen]
    call ks_free
    mov qword [ks_hqx], 0
    ret

; ---- resources -------------------------------------------------------------------

; EAX = type (e.g. 'cicn'), EBX = ID -> RSI = data, ECX = length, in the
; current scheme's resource fork. CF=1 if it is not there.
ks_res:
    push rax
    push rbx
    push rdx
    push rdi
    push r8
    push r9
    push r10
    push r11
    mov r8, [ks_fork]
    test r8, r8
    jz .no
    mov r11, r8
    add r11, [ks_flen]          ; end of the fork
    BE32 r9d, [r8 + 4]          ; map
    add r9, r8
    BE16 edx, [r9 + 24]         ; type list
    lea r10, [r9 + rdx]
    lea rdi, [r10 + 2]
    cmp rdi, r11
    ja .no
    BE16S ecx, [r10]            ; types - 1
    inc ecx
.type:
    test ecx, ecx
    jle .no
    lea rdx, [rdi + 8]
    cmp rdx, r11
    ja .no
    cmp [rdi], eax
    je .found_type
    add rdi, 8
    dec ecx
    jmp .type
.found_type:
    BE16 ecx, [rdi + 4]         ; resources - 1
    inc ecx
    BE16 edx, [rdi + 6]
    lea rdi, [r10 + rdx]        ; reference list
    movsx ebx, bx
.ref:
    test ecx, ecx
    jz .no
    lea rdx, [rdi + 12]
    cmp rdx, r11
    ja .no
    BE16S edx, [rdi]
    cmp edx, ebx
    je .found
    add rdi, 12
    dec ecx
    jmp .ref
.found:
    BE32 edx, [rdi + 4]
    and edx, 0x00FFFFFF
    BE32 eax, [r8]              ; data area
    lea rsi, [r8 + rax]
    add rsi, rdx
    lea rdx, [rsi + 4]
    cmp rdx, r11
    ja .no
    BE32 ecx, [rsi]
    add rsi, 4
    lea rdx, [rsi + rcx]
    cmp rdx, r11
    ja .no
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rdx
    pop rbx
    pop rax
    clc
    ret
.no:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rdx
    pop rbx
    pop rax
    stc
    ret

; ---- images: 32-bit pixels 0xAARRGGBB, alpha 0 = transparent -------------------

; ECX = width, EDX = height -> RAX = image (dd w, dd h, pixels) from the pool, or 0
ks_img_new:
    push rbx
    push rdx
    mov eax, ecx
    imul eax, edx
    lea rax, [rax * 4 + 8 + 15]
    and rax, -16
    mov rbx, [ks_pool_used]
    add rax, rbx
    cmp rax, KS_POOL_SIZE
    ja .full
    mov [ks_pool_used], rax
    mov rax, [ks_pool]
    add rax, rbx
    mov [rax], ecx
    mov [rax + 4], edx
    pop rdx
    pop rbx
    ret
.full:
    xor eax, eax
    pop rdx
    pop rbx
    ret

; RSI = colour table ('clut' layout), RDX = end of the resource: fills the
; palette in the workspace (missing entries stay black)
ks_ctab:
    SAVE
    mov rdi, [ks_ws]
    add rdi, WS_PAL
    push rdi
    mov eax, 0xFF000000
    mov ecx, 256
    rep stosd
    pop rdi
    lea rax, [rsi + 8]
    cmp rax, rdx
    ja .done
    BE16 r8d, [rsi + 4]         ; flags: 0x8000 = index by position
    BE16S ecx, [rsi + 6]
    inc ecx
    cmp ecx, 256
    jbe .n
    mov ecx, 256
.n:
    lea rbx, [rsi + 8]
    xor r9d, r9d
.e:
    cmp r9d, ecx
    jae .done
    lea rax, [rbx + 8]
    cmp rax, rdx
    ja .done
    mov eax, r9d
    test r8d, 0x8000
    jnz .idx
    BE16 eax, [rbx]
    cmp eax, 255
    ja .next
.idx:
    movzx r10d, byte [rbx + 2]  ; high bytes of red, green, blue
    shl r10d, 8
    mov r10b, [rbx + 4]
    shl r10d, 8
    mov r10b, [rbx + 6]
    or r10d, 0xFF000000
    mov [rdi + rax * 4], r10d
.next:
    add rbx, 8
    inc r9d
    jmp .e
.done:
    RESTORE
    ret

; R8 = row, ECX = x, EBX = bits per pixel (1, 2, 4, 8) -> EAX = pixel value
ks_getpix:
    push rcx
    push rdx
    mov eax, ecx
    imul eax, ebx               ; bit position
    mov edx, eax
    shr edx, 3
    movzx edx, byte [r8 + rdx]
    and eax, 7
    add eax, ebx
    mov ecx, 8
    sub ecx, eax
    shr edx, cl
    mov ecx, ebx
    mov eax, 1
    shl eax, cl
    dec eax
    and eax, edx
    pop rdx
    pop rcx
    ret

; EBX = ID -> RAX = colour icon ('cicn') as an image, or 0
ks_cicn:
    SAVE
    mov eax, 'cicn'
    call ks_res
    jc .none
    cmp ecx, 82
    jb .none
    mov r15, rsi
    lea r14, [rsi + rcx]        ; end
    BE16 r12d, [rsi + 4]
    and r12d, 0x3FFF            ; row bytes
    BE16S eax, [rsi + 6]
    BE16S edx, [rsi + 10]
    sub edx, eax                ; height
    BE16S eax, [rsi + 8]
    BE16S ecx, [rsi + 12]
    sub ecx, eax                ; width
    BE16 ebx, [rsi + 32]        ; bits per pixel
    cmp ecx, 1
    jl .none
    cmp ecx, 1024
    jg .none
    cmp edx, 1
    jl .none
    cmp edx, 1024
    jg .none
    cmp ebx, 8
    ja .none
    mov eax, 0x116              ; 1, 2, 4 or 8
    bt eax, ebx
    jnc .none
    mov r10d, ecx               ; width
    mov r11d, edx               ; height
    mov eax, ecx
    imul eax, ebx
    add eax, 7
    shr eax, 3
    cmp r12d, eax
    jb .none
    BE16 r13d, [rsi + 54]
    and r13d, 0x3FFF            ; mask row bytes
    BE16 eax, [rsi + 68]
    and eax, 0x3FFF             ; 1-bit icon row bytes
    lea r9, [rsi + 82]          ; mask
    mov edx, r13d
    imul edx, r11d
    add eax, r13d               ; mask + icon rows
    imul eax, r11d
    lea rsi, [r9 + rax]         ; colour table
    lea rax, [rsi + 8]
    cmp rax, r14
    ja .none
    mov rdx, r14
    call ks_ctab
    BE16S eax, [rsi + 6]
    inc eax
    lea rax, [rax * 8 + 8]
    add rsi, rax                ; pixels
    mov eax, r12d
    imul eax, r11d
    add rax, rsi
    cmp rax, r14
    ja .none
    mov ecx, r10d
    mov edx, r11d
    call ks_img_new
    test rax, rax
    jz .none
    mov [ks_tmp_img], rax
    lea rdi, [rax + 8]
    mov rbp, [ks_ws]
    add rbp, WS_PAL
    xor edx, edx                ; y
.row:
    cmp edx, r11d
    jae .done
    mov r8, rsi
    mov eax, edx
    imul eax, r12d
    add r8, rax
    xor ecx, ecx
.px:
    cmp ecx, r10d
    jae .nrow
    call ks_getpix
    mov eax, [rbp + rax * 4]
    test r13d, r13d
    jz .put
    push rax
    push rcx
    mov eax, edx                ; mask bit
    imul eax, r13d
    push rdx
    mov edx, ecx
    shr edx, 3
    add eax, edx
    movzx eax, byte [r9 + rax]
    and ecx, 7
    xor ecx, 7
    shr eax, cl
    pop rdx
    test eax, 1
    pop rcx
    pop rax
    jnz .put
    xor eax, eax
.put:
    stosd
    inc ecx
    jmp .px
.nrow:
    inc edx
    jmp .row
.done:
    RESTORE
    mov rax, [ks_tmp_img]
    ret
.none:
    RESTORE
    xor eax, eax
    ret

; EBX = ID -> RAX = pixel pattern ('ppat', colour pixmap patterns only) as
; an image, or 0
ks_ppat:
    SAVE
    mov eax, 'ppat'
    call ks_res
    jc .none
    cmp ecx, 64
    jb .none
    mov r15, rsi
    lea r14, [rsi + rcx]
    BE16 eax, [rsi]
    cmp eax, 1                  ; pixmap pattern
    jne .none
    BE32 eax, [rsi + 2]         ; pixmap
    lea r9, [rsi + rax]
    lea rax, [r9 + 50]
    cmp rax, r14
    ja .none
    BE32 eax, [rsi + 6]         ; pixel data
    lea r13, [rsi + rax]
    BE16 r12d, [r9 + 4]
    and r12d, 0x3FFF
    BE16S eax, [r9 + 6]
    BE16S edx, [r9 + 10]
    sub edx, eax
    BE16S eax, [r9 + 8]
    BE16S ecx, [r9 + 12]
    sub ecx, eax
    BE16 ebx, [r9 + 32]
    cmp ecx, 1
    jl .none
    cmp ecx, 1024
    jg .none
    cmp edx, 1
    jl .none
    cmp edx, 1024
    jg .none
    mov r10d, ecx
    mov r11d, edx
    mov eax, r12d
    imul eax, r11d
    add rax, r13
    cmp rax, r14
    ja .none
    mov eax, ecx
    imul eax, ebx
    add eax, 7
    shr eax, 3
    cmp r12d, eax
    jb .none
    cmp ebx, 16
    je .ok
    cmp ebx, 32
    je .ok
    cmp ebx, 8
    ja .none
    mov eax, 0x116
    bt eax, ebx
    jnc .none
    BE32 eax, [r9 + 42]         ; colour table
    lea rsi, [r15 + rax]
    lea rax, [rsi + 8]
    cmp rax, r14
    ja .none
    mov rdx, r14
    call ks_ctab
.ok:
    mov ecx, r10d
    mov edx, r11d
    call ks_img_new
    test rax, rax
    jz .none
    mov [ks_tmp_img], rax
    lea rdi, [rax + 8]
    mov rbp, [ks_ws]
    add rbp, WS_PAL
    xor edx, edx
.row:
    cmp edx, r11d
    jae .done
    mov r8, r13
    mov eax, edx
    imul eax, r12d
    add r8, rax
    xor ecx, ecx
.px:
    cmp ecx, r10d
    jae .nrow
    cmp ebx, 32
    je .p32
    cmp ebx, 16
    je .p16
    call ks_getpix
    mov eax, [rbp + rax * 4]
    jmp .put
.p32:
    mov eax, [r8 + rcx * 4]
    bswap eax                   ; xRGB, big-endian
    or eax, 0xFF000000
    jmp .put
.p16:
    movzx eax, word [r8 + rcx * 2]
    xchg al, ah                 ; xRRRRRGG GGGBBBBB
    push rcx
    push rdx
    mov esi, eax
    shr eax, 10                 ; 5-bit channels to 8 bits: (v << 3) | (v >> 2)
    and eax, 31
    mov edx, eax
    shl eax, 3
    shr edx, 2
    or eax, edx
    shl eax, 16
    mov ecx, eax
    mov eax, esi
    shr eax, 5
    and eax, 31
    mov edx, eax
    shl eax, 3
    shr edx, 2
    or eax, edx
    shl eax, 8
    or ecx, eax
    mov eax, esi
    and eax, 31
    mov edx, eax
    shl eax, 3
    shr edx, 2
    or eax, edx
    or eax, ecx
    or eax, 0xFF000000
    pop rdx
    pop rcx
.put:
    stosd
    inc ecx
    jmp .px
.nrow:
    inc edx
    jmp .row
.done:
    RESTORE
    mov rax, [ks_tmp_img]
    ret
.none:
    RESTORE
    xor eax, eax
    ret

; RAX = image, ECX = x, EDX = y -> EAX = pixel (0 = transparent or outside)
ks_px:
    test rax, rax
    jz .out
    cmp ecx, [rax]
    jae .out
    cmp edx, [rax + 4]
    jae .out
    push rdx
    imul edx, [rax]
    add edx, ecx
    mov eax, [rax + 8 + rdx * 4]
    pop rdx
    ret
.out:
    xor eax, eax
    ret

; RAX = image -> EAX = average colour of its opaque pixels (EAX = -1 if none)
ks_avg:
    SAVE
    test rax, rax
    jz .none
    mov ecx, [rax]
    imul ecx, [rax + 4]
    lea rsi, [rax + 8]
    xor r8, r8                  ; red, green, blue sums
    xor r9, r9
    xor r10, r10
    xor r11, r11                ; count
.l:
    test ecx, ecx
    jz .d
    mov eax, [rsi]
    add rsi, 4
    dec ecx
    test eax, 0xFF000000
    jz .l
    movzx edx, al
    add r10, rdx
    movzx edx, ah
    add r9, rdx
    shr eax, 16
    movzx edx, al
    add r8, rdx
    inc r11
    jmp .l
.d:
    test r11, r11
    jz .none
    mov rax, r8
    xor edx, edx
    div r11
    mov ebx, eax
    shl ebx, 16
    mov rax, r9
    xor edx, edx
    div r11
    shl eax, 8
    or ebx, eax
    mov rax, r10
    xor edx, edx
    div r11
    or ebx, eax
    mov [ks_tmp_px], ebx
    RESTORE
    mov eax, [ks_tmp_px]
    ret
.none:
    RESTORE
    mov eax, -1
    ret

; =============================================================================
;  Kaleidoscope schemes, part 3: turning a scheme into the desktop's look,
;  and drawing with it
;
;  Two generations of scheme are understood:
;    * Kaleidoscope 2 schemes describe each window with a colour icon
;      ('cicn' -14335 active, -14336 inactive) and a layout ('wnd#' -14336):
;      a content rectangle, the title, and for each side a list of pieces
;      that stay fixed or are tiled to fill the width (part 8 and up) or
;      to make room for the title (part 5).
;    * Older (1.x) schemes give a close box ('cicn' -14332 / -14336) and
;      title-bar "racing stripes" (-14331); the frame is built around them.
;  Menu bar ('cicn' -12240 or 'ppat' -12288), selection colour (-12236 /
;  -12287), status placard (-9791) and the desktop pattern ('ppat' 17) are
;  used where the scheme has them. Schemes that draw windows with their own
;  68k code (WDEF) get the frame built from their colours.
; =============================================================================

; EAX = 0xRRGGBB -> EAX = brightness 0..255
ks_lum:
    push rbx
    push rcx
    push rdx
    mov ebx, eax
    shr eax, 16
    and eax, 0xFF
    imul eax, 299
    mov ecx, ebx
    shr ecx, 8
    and ecx, 0xFF
    imul ecx, 587
    add eax, ecx
    and ebx, 0xFF
    imul ebx, 114
    add eax, ebx
    xor edx, edx
    mov ecx, 1000
    div ecx
    pop rdx
    pop rcx
    pop rbx
    ret

; EAX = text colour, EBX = background -> EAX = the text colour, or black or
; white if it would be hard to read there
ks_fixtext:
    push rcx
    push rdx
    and eax, 0xFFFFFF
    mov ecx, eax
    call ks_lum
    mov edx, eax
    mov eax, ebx
    and eax, 0xFFFFFF
    call ks_lum
    sub edx, eax
    jns .abs
    neg edx
.abs:
    cmp edx, 100
    jae .keep
    cmp eax, 140
    mov eax, 0x000000
    jae .ret
    mov eax, 0xFFFFFF
    jmp .ret
.keep:
    mov eax, ecx
.ret:
    pop rdx
    pop rcx
    ret

; EAX = type -> CF=1 if the current fork has no resource of that type
ks_has_type:
    push rbx
    push rcx
    push rsi
    push rax
    mov rsi, [ks_fork]
    BE32 ebx, [rsi + 4]
    add rbx, rsi
    BE16 ecx, [rbx + 24]
    add rbx, rcx                ; type list
    BE16S ecx, [rbx]
    inc ecx
    add rbx, 2
    pop rax
.l:
    test ecx, ecx
    jle .no
    cmp [rbx], eax
    je .yes
    add rbx, 8
    dec ecx
    jmp .l
.yes:
    pop rsi
    pop rcx
    pop rbx
    clc
    ret
.no:
    pop rsi
    pop rcx
    pop rbx
    stc
    ret

; EBX = 'cinf' ID, EDX = offset of a (y, x) pair in it (6 background,
; 10 text) and RAX = image -> EAX = that pixel, -1 if there is none
ks_cinf_px:
    push rcx
    push rsi
    push rdi
    mov rdi, rax
    push rdx
    mov eax, 'cinf'
    call ks_res
    pop rdx
    jc .none
    lea eax, [edx + 4]
    cmp ecx, eax
    jb .none
    BE16S eax, [rsi + rdx]      ; y
    BE16S ecx, [rsi + rdx + 2]  ; x
    mov edx, eax
    mov rax, rdi
    call ks_px
    test eax, 0xFF000000
    jz .none
    and eax, 0xFFFFFF
    jmp .ret
.none:
    mov eax, -1
.ret:
    pop rdi
    pop rsi
    pop rcx
    ret

; RAX = image, EBX = 'cinf' ID: the scheme keeps colour samples (text,
; background) as pixels inside the part of the image that gets tiled;
; paint the text sample over with the background one
ks_fix_sample:
    test rax, rax
    jz .r
    SAVE
    mov rdi, rax
    mov eax, 'cinf'
    call ks_res
    jc .done
    cmp ecx, 14
    jb .done
    BE16S eax, [rsi + 6]        ; background y, x
    BE16S ebx, [rsi + 8]
    BE16S ecx, [rsi + 10]       ; text y, x
    BE16S edx, [rsi + 12]
    mov r8d, [rdi]              ; width
    mov r9d, [rdi + 4]          ; height
    cmp eax, r9d
    jae .done
    cmp ebx, r8d
    jae .done
    cmp ecx, r9d
    jae .done
    cmp edx, r8d
    jae .done
    imul eax, r8d
    add eax, ebx
    mov eax, [rdi + 8 + rax * 4]
    imul ecx, r8d
    add ecx, edx
    mov [rdi + 8 + rcx * 4], eax
.done:
    RESTORE
.r:
    ret

; EBX = 'cinf' ID -> EAX = its corner size (0 if none)
ks_cinf_corner:
    push rcx
    push rsi
    mov eax, 'cinf'
    call ks_res
    mov eax, 0
    jc .r
    test ecx, ecx
    jz .r
    movzx eax, byte [rsi]
.r:
    pop rsi
    pop rcx
    ret

; -> EAX = content colour of the scheme's dialog colour table, -1 if none
ks_dctb_content:
    push rbx
    push rcx
    push rdx
    push rsi
    mov eax, 'dctb'
    mov ebx, -14336
    call ks_res
    jc .none
    cmp ecx, 8
    jb .none
    lea rdx, [rsi + rcx]
    BE16S ecx, [rsi + 6]
    inc ecx
    add rsi, 8
.l:
    test ecx, ecx
    jle .none
    lea rax, [rsi + 8]
    cmp rax, rdx
    ja .none
    cmp word [rsi], 0           ; part 0: content
    je .hit
    add rsi, 8
    dec ecx
    jmp .l
.hit:
    movzx eax, byte [rsi + 2]
    shl eax, 8
    mov al, [rsi + 4]
    shl eax, 8
    mov al, [rsi + 6]
    jmp .ret
.none:
    mov eax, -1
.ret:
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; Read the window layout 'wnd#' -14336. CF=1 if it is missing or unusable.
ks_read_wnd:
    SAVE
    mov eax, 'wnd#'
    mov ebx, -14336
    call ks_res
    jc .bad
    lea r15, [rsi + rcx]        ; end
    mov dword [ks_has_title], 0
    mov dword [ks_ct_r], 0
    BE16S ecx, [rsi]            ; rectangles - 1
    inc ecx
    add rsi, 2
    cmp ecx, 0
    jle .bad
.rect:
    test ecx, ecx
    jz .sides
    lea rax, [rsi + 10]
    cmp rax, r15
    ja .bad
    BE16S eax, [rsi]            ; part
    lea rdi, [ks_ct_t]
    cmp eax, 0
    je .r
    lea rdi, [ks_tt_t]
    cmp eax, 4
    jne .nr
    mov dword [ks_has_title], 1
.r:
    BE16S eax, [rsi + 2]
    mov [rdi], eax              ; top, left, bottom, right
    BE16S eax, [rsi + 4]
    mov [rdi + 4], eax
    BE16S eax, [rsi + 6]
    mov [rdi + 8], eax
    BE16S eax, [rsi + 8]
    mov [rdi + 12], eax
.nr:
    add rsi, 10
    dec ecx
    jmp .rect
.sides:                         ; top, bottom, left (right is not needed)
    lea rdi, [ks_list_top]
    lea rbx, [ks_n_top]
    mov r8d, 3
.side:
    lea rax, [rsi + 2]
    cmp rax, r15
    ja .bad
    BE16S ecx, [rsi]
    inc ecx
    add rsi, 2
    xor edx, edx
.pair:
    test ecx, ecx
    jle .side_done
    lea rax, [rsi + 4]
    cmp rax, r15
    ja .bad
    cmp edx, KS_LIST_MAX
    jae .skip
    BE16S eax, [rsi]
    mov [rdi + rdx * 8], eax
    BE16S eax, [rsi + 2]
    mov [rdi + rdx * 8 + 4], eax
    inc edx
.skip:
    add rsi, 4
    dec ecx
    jmp .pair
.side_done:
    mov [rbx], edx
    add rdi, KS_LIST_MAX * 8
    add rbx, 4
    dec r8d
    jnz .side
    mov rax, [ks_win_a]         ; the content rectangle must be inside
    mov eax, [rax]
    mov ecx, [ks_ct_r]
    cmp ecx, eax
    ja .bad
    cmp ecx, [ks_ct_l]
    jle .bad
    mov rax, [ks_win_a]
    mov eax, [rax + 4]
    mov ecx, [ks_ct_b]
    cmp ecx, eax
    ja .bad
    cmp ecx, [ks_ct_t]
    jle .bad
    cmp dword [ks_ct_t], 0
    jl .bad
    cmp dword [ks_ct_l], 0
    jl .bad
    RESTORE
    clc
    ret
.bad:
    RESTORE
    stc
    ret

; Build the look from the scheme in ks_fork
ks_build:
    SAVE
    mov qword [ks_pool_used], 0
    xor eax, eax
    lea rdi, [ks_imgs]
    mov ecx, KS_NIMGS
    rep stosq
    mov dword [ks_kind], 3
    mov ebx, -14335             ; Kaleidoscope 2 window?
    call ks_cicn
    test rax, rax
    jz .try_old
    mov [ks_win_a], rax
    call ks_read_wnd
    jc .try_old
    mov ebx, -14336
    call ks_cicn
    mov rcx, [ks_win_a]         ; the inactive one must have the same size
    test rax, rax
    jz .same
    mov edx, [rax]
    cmp edx, [rcx]
    jne .same
    mov edx, [rax + 4]
    cmp edx, [rcx + 4]
    je .inact
.same:
    mov rax, rcx
.inact:
    mov [ks_win_i], rax
    mov dword [ks_kind], 1
    jmp .parts
.try_old:
    mov qword [ks_win_a], 0
    mov ebx, -14332
    call ks_cicn
    test rax, rax
    jz .parts
    mov [ks_close_a], rax
    mov ebx, -14336
    call ks_cicn
    mov [ks_close_i], rax
    mov ebx, -14331
    call ks_cicn
    test rax, rax
    jnz .stripes
    mov ebx, -14331
    call ks_ppat
.stripes:
    mov [ks_stripes], rax
    mov dword [ks_kind], 2

.parts:
    mov ebx, 17                 ; desktop pattern
    call ks_ppat
    mov [ks_desk], rax
    mov ebx, -12240             ; menu bar
    call ks_cicn
    mov [ks_menu], rax
    mov ebx, -12240
    call ks_cinf_corner
    mov [ks_menu_c], eax
    mov ebx, -12288
    call ks_ppat
    mov [ks_menu_pat], rax
    mov ebx, -12288
    call ks_cicn
    mov [ks_menu_ovl], rax
    mov ebx, -9791              ; status placard
    call ks_cicn
    mov [ks_plac], rax
    mov ebx, -9791
    call ks_cinf_corner
    mov [ks_plac_c], eax

    ; ---- panel colour
    mov eax, -1
    cmp dword [ks_kind], 1
    jne .pane2
    mov ecx, [ks_ct_l]
    add ecx, [ks_ct_r]
    shr ecx, 1
    mov edx, [ks_ct_t]
    add edx, [ks_ct_b]
    shr edx, 1
    mov rax, [ks_win_a]
    call ks_px
    test eax, 0xFF000000
    jz .pane2
    and eax, 0xFFFFFF
    jmp .pane_ok
.pane2:
    call ks_dctb_content
    cmp eax, -1
    jne .pane_ok
    mov eax, 0xFFFFFF
.pane_ok:
    mov [tc_panel], eax
    mov r12d, eax               ; panel

    ; ---- selection
    mov r13d, -1                ; selection colour
    mov r14d, -1                ; its text
    mov ebx, -12236
    call ks_cicn
    test rax, rax
    jz .sel_old
    mov r15, rax
    mov ebx, -12236
    mov edx, 6
    call ks_cinf_px
    mov r13d, eax
    mov rax, r15
    mov ebx, -12236
    mov edx, 10
    call ks_cinf_px
    mov r14d, eax
    cmp r13d, -1
    jne .sel_done
    mov rax, r15
    call ks_avg
    mov r13d, eax
    jmp .sel_done
.sel_old:
    mov ebx, -12287
    call ks_ppat
    test rax, rax
    jnz .sel_avg
    mov ebx, -12287
    call ks_cicn
.sel_avg:
    call ks_avg
    mov r13d, eax
.sel_done:
    cmp r13d, -1
    jne .sel_have
    mov r13d, 0x333399
.sel_have:
    and r13d, 0xFFFFFF
    mov eax, r13d               ; different enough from the panel?
    call ks_lum
    mov ecx, eax
    mov eax, r12d
    call ks_lum
    sub ecx, eax
    jns .sd
    neg ecx
.sd:
    cmp ecx, 24
    jae .sel_ok
    mov r13d, 0x333399
    cmp eax, 100
    jae .sel_ok
    mov r13d, 0xB0B8FF
.sel_ok:
    mov [tc_sel], r13d
    mov eax, r14d
    cmp eax, -1
    jne .st
    xor eax, eax
.st:
    mov ebx, r13d
    call ks_fixtext
    mov [tc_seltext], eax

    ; ---- text colours from the panel's brightness
    mov eax, r12d
    call ks_lum
    cmp eax, 128
    jb .dark
    mov dword [tc_text], 0x000000
    mov dword [tc_prog], 0x006A00
    jmp .tc
.dark:
    mov dword [tc_text], 0xF0F0F0
    mov dword [tc_prog], 0x8CF08A
.tc:
    mov esi, [tc_text]
    mov edi, r12d
    mov eax, 110
    call lerp
    mov [tc_dim], eax
    mov eax, r13d               ; accent: the selection colour, if readable
    mov ebx, r12d
    call ks_lum
    push rax
    mov eax, r12d
    call ks_lum
    pop rcx
    sub ecx, eax
    jns .ad
    neg ecx
.ad:
    mov eax, r13d
    cmp ecx, 90
    jae .accent
    mov esi, r13d
    mov edi, [tc_text]
    mov eax, 170
    call lerp
.accent:
    mov [tc_brass], eax
    mov [tc_mark], eax
    mov [tc_bigtime], eax
    mov [tc_bigshadow], r12d
    mov esi, r12d
    mov edi, r13d
    mov eax, 110
    call lerp
    mov [tc_sel_off], eax
    mov esi, r12d
    mov edi, [tc_text]
    mov eax, 70
    call lerp
    mov [tc_sep], eax
    mov esi, r12d
    mov edi, [tc_text]
    mov eax, 40
    call lerp
    mov [tc_track], eax
    mov [tc_thumb], r13d
    mov esi, r13d
    mov edi, 0xFFFFFF
    mov eax, 100
    call lerp
    mov [tc_thumbhi], eax

    ; ---- desktop, menu bar and status bar colours
    mov rax, [ks_desk]
    call ks_avg
    cmp eax, -1
    jne .dk
    mov eax, KS_DESK_DEFAULT
.dk:
    mov [ks_desk_col], eax
    mov rax, [ks_menu]          ; menu bar
    test rax, rax
    jnz .mbg
    mov rax, [ks_menu_pat]
.mbg:
    call ks_avg
    cmp eax, -1
    jne .mb
    mov eax, 0xEEEEEE
.mb:
    mov r15d, eax
    mov rax, [ks_menu]          ; the scheme's own background sample
    test rax, rax
    jz .mbc
    mov ebx, -12240
    mov edx, 6
    call ks_cinf_px
    cmp eax, -1
    je .mbc
    mov r15d, eax
.mbc:
    mov [ks_menu_col], r15d
    xor eax, eax
    mov rcx, [ks_menu]
    test rcx, rcx
    jz .mt
    mov rax, rcx
    mov ebx, -12240
    mov edx, 10
    call ks_cinf_px
    cmp eax, -1
    jne .mt
    xor eax, eax
.mt:
    mov ebx, r15d
    call ks_fixtext
    mov [ks_menu_text], eax
    mov rax, [ks_plac]          ; status bar
    test rax, rax
    jz .sb_menu
    call ks_avg
    mov r15d, eax
    mov rax, [ks_plac]
    mov ebx, -9791
    mov edx, 6
    call ks_cinf_px
    cmp eax, -1
    je .sbg
    mov r15d, eax
.sbg:
    mov rax, [ks_plac]
    mov ebx, -9791
    mov edx, 10
    call ks_cinf_px
    cmp eax, -1
    jne .sbt
    xor eax, eax
.sbt:
    mov ebx, r15d
    call ks_fixtext
    mov [ks_status_text], eax
    jmp .titles
.sb_menu:
    mov eax, [ks_menu_text]
    mov [ks_status_text], eax

.titles:                        ; samples read: clear them out of the bars
    mov rax, [ks_menu]
    mov ebx, -12240
    call ks_fix_sample
    mov rax, [ks_plac]
    mov ebx, -9791
    call ks_fix_sample
                                ; title bar colours of older schemes
    mov eax, r13d
    mov [ks_band_a], eax
    mov esi, r13d
    mov edi, r12d
    mov eax, 160
    call lerp
    mov [ks_band_i], eax
    mov dword [ks_fc], 0x000000
    cmp dword [ks_kind], 2
    jne .done
    mov rax, [ks_close_a]
    xor ecx, ecx
    xor edx, edx
    call ks_px
    test eax, 0xFF000000
    jz .fc
    and eax, 0xFFFFFF
    mov [ks_fc], eax
.fc:
    mov rax, [ks_close_a]
    mov ecx, 1
    mov edx, [rax + 4]
    shr edx, 1
    call ks_px
    test eax, 0xFF000000
    jz .bi
    and eax, 0xFFFFFF
    mov [ks_band_a], eax
.bi:
    mov rax, [ks_close_i]
    mov ecx, 1
    test rax, rax
    jz .done
    mov edx, [rax + 4]
    shr edx, 1
    call ks_px
    test eax, 0xFF000000
    jz .done
    and eax, 0xFFFFFF
    mov [ks_band_i], eax
.done:
    RESTORE
    ret

; ---- stretching: source segments -> a map from target to source positions -----

; RSI = list of (part, end) dword pairs, ECX = pairs, EDX = source size.
; -> EAX = segments in the workspace (16 bytes: start, length, kind, target
; length; kind 0 fixed, 1 tiled, 2 title). EBX = 1 if any piece stretches.
ks_segs_list:
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    mov rdi, [ks_ws]
    add rdi, WS_SEGS
    xor eax, eax                ; segments
    xor ebx, ebx
    xor r8d, r8d                ; start of the next piece
.l:
    test ecx, ecx
    jz .tail
    mov r9d, [rsi + 4]          ; end
    cmp r9d, edx
    jle .e
    mov r9d, edx
.e:
    cmp r9d, r8d
    jle .next
    cmp eax, 60
    jae .next
    mov [rdi], r8d
    push r9
    sub r9d, r8d
    mov [rdi + 4], r9d
    pop r9
    push rcx
    mov ecx, [rsi]              ; part
    xor r10d, r10d
    cmp ecx, 5
    jne .k8
    mov r10d, 2
    mov ebx, 1
    jmp .kd
.k8:
    cmp ecx, 8
    je .tile
    cmp ecx, 11
    jl .kd
.tile:
    mov r10d, 1
    mov ebx, 1
.kd:
    pop rcx
    mov [rdi + 8], r10d
    add rdi, 16
    inc eax
    mov r8d, r9d
.next:
    add rsi, 8
    dec ecx
    jmp .l
.tail:
    cmp r8d, edx                ; the rest stays as it is
    jge .done
    mov [rdi], r8d
    mov ecx, edx
    sub ecx, r8d
    mov [rdi + 4], ecx
    mov dword [rdi + 8], 0
    inc eax
.done:
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    ret

; EAX = a, EBX = b, EDX = source size: fixed [0, a), tiled [a, b), fixed
; [b, size) -> EAX = 3 segments
ks_segs3:
    push rcx
    push rdi
    cmp ebx, edx
    jle .b
    mov ebx, edx
.b:
    cmp eax, ebx
    jl .ok
    mov eax, edx                ; nothing sensible: tile the middle pixel
    shr eax, 1
    lea ebx, [eax + 1]
.ok:
    mov rdi, [ks_ws]
    add rdi, WS_SEGS
    mov dword [rdi], 0
    mov [rdi + 4], eax
    mov dword [rdi + 8], 0
    mov [rdi + 16], eax
    mov ecx, ebx
    sub ecx, eax
    mov [rdi + 20], ecx
    mov dword [rdi + 24], 1
    mov [rdi + 32], ebx
    mov ecx, edx
    sub ecx, ebx
    mov [rdi + 36], ecx
    mov dword [rdi + 40], 0
    mov eax, 3
    pop rdi
    pop rcx
    ret

; RDI = map, EDX = target length, EAX = segments, ECX = room the title
; needs (0 if none). Fills the map; ks_title_x/w = where the title piece went.
ks_map:
    SAVE
    mov r12, rdi
    mov r13d, edx
    mov r14d, eax
    mov r15d, ecx
    mov dword [ks_title_w], 0
    mov dword [ks_title_x], 0
    mov rsi, [ks_ws]
    add rsi, WS_SEGS
    xor r8d, r8d                ; fixed
    xor r9d, r9d                ; tiled
    xor r10d, r10d              ; title segment (pointer) or 0
    xor ecx, ecx
    mov rdi, rsi
.sum:
    cmp ecx, r14d
    jae .summed
    mov eax, [rdi + 4]
    cmp dword [rdi + 8], 1
    je .s1
    cmp dword [rdi + 8], 2
    je .s2
    add r8d, eax
    jmp .sn
.s1:
    add r9d, eax
    jmp .sn
.s2:
    mov r10, rdi
.sn:
    add rdi, 16
    inc ecx
    jmp .sum
.summed:
    mov ebx, r13d               ; room left for tiled and title pieces
    sub ebx, r8d
    test r10, r10
    jz .tiles
    mov eax, [r10 + 4]          ; the title: its own size or what it needs
    cmp eax, r15d
    jge .tw
    mov eax, r15d
.tw:
    cmp eax, ebx
    jle .tw2
    mov eax, ebx
.tw2:
    test eax, eax
    jns .tw3
    xor eax, eax
.tw3:
    test r9d, r9d               ; nothing else stretches: it takes it all
    jnz .tw4
    mov eax, ebx
    test eax, eax
    jns .tw4
    xor eax, eax
.tw4:
    mov [r10 + 12], eax
    sub ebx, eax
.tiles:
    test ebx, ebx
    jns .t0
    xor ebx, ebx
.t0:
    xor ecx, ecx
    mov rdi, rsi
    xor r11d, r11d              ; given out so far
.dist:
    cmp ecx, r14d
    jae .fill
    mov eax, [rdi + 4]
    cmp dword [rdi + 8], 0
    je .fixed
    cmp dword [rdi + 8], 2
    je .dn
    test r9d, r9d
    jz .dn
    imul eax, ebx               ; its share of the room
    xor edx, edx
    div r9d
    mov [rdi + 12], eax
    add r11d, eax
    mov [ks_last_tile], rdi
    jmp .dn
.fixed:
    mov [rdi + 12], eax
.dn:
    add rdi, 16
    inc ecx
    jmp .dist
.fill:
    test r9d, r9d               ; rounding: the last tiled piece gets the rest
    jz .f0
    mov rdi, [ks_last_tile]
    mov eax, ebx
    sub eax, r11d
    add [rdi + 12], eax
.f0:
    xor r8d, r8d                ; target position
    xor ecx, ecx
    mov rdi, rsi
    xor ebp, ebp                ; last source position
.seg:
    cmp ecx, r14d
    jae .pad
    mov r9d, [rdi]              ; start
    mov r10d, [rdi + 4]         ; length
    mov r11d, [rdi + 12]        ; target length
    cmp dword [rdi + 8], 2
    jne .k
    mov [ks_title_x], r8d
    mov [ks_title_w], r11d
.k:
    xor ebx, ebx
.px:
    cmp ebx, r11d
    jae .segn
    cmp r8d, r13d
    jae .done
    mov eax, ebx
    cmp dword [rdi + 8], 0
    jne .tile
    cmp eax, r10d
    jb .put
    lea eax, [r10d - 1]
    jmp .put
.tile:
    xor edx, edx
    div r10d
    mov eax, edx
.put:
    add eax, r9d
    mov ebp, eax
    mov [r12 + r8 * 4], eax
    inc r8d
    inc ebx
    jmp .px
.segn:
    add rdi, 16
    inc ecx
    jmp .seg
.pad:
    cmp r8d, r13d
    jae .done
    mov [r12 + r8 * 4], ebp
    inc r8d
    jmp .pad
.done:
    RESTORE
    ret

; Draw RAX = image at R8D, R9D (may be negative), size R10D x R11D, through
; the row map and column maps in the workspace: source rows above ks_split_t
; use the top map, rows from ks_split_b on the bottom map, the rest the
; middle one. Transparent pixels are skipped; only columns from ks_clip_x0
; to ks_clip_x1 are drawn.
ks_blit:
    SAVE
    mov r15, rax
    mov r12, [ks_ws]
    xor ebx, ebx                ; target row
.row:
    cmp ebx, r11d
    jae .done
    lea eax, [r9d + ebx]
    cmp eax, 0
    jl .nrow
    cmp eax, [fb_h]
    jge .nrow
    mov r13d, [r12 + WS_ROWMAP + rbx * 4]   ; source row
    lea r14, [r12 + WS_COLM]
    cmp r13d, [ks_split_t]
    jge .nt
    lea r14, [r12 + WS_COLT]
.nt:
    cmp r13d, [ks_split_b]
    jl .nb
    lea r14, [r12 + WS_COLB]
.nb:
    mov ecx, [r15]
    imul r13d, ecx
    lea rbp, [r15 + 8 + r13 * 4]  ; source row
    push rbx
    mov ebx, eax
    xor eax, eax
    call pixel_addr             ; RDI = row start in the back buffer
    pop rbx
    xor ecx, ecx
.col:
    cmp ecx, r10d
    jae .nrow
    lea eax, [r8d + ecx]
    cmp eax, [ks_clip_x0]
    jl .ncol
    cmp eax, [ks_clip_x1]
    jge .ncol
    mov edx, [r14 + rcx * 4]
    mov edx, [rbp + rdx * 4]
    test edx, 0xFF000000
    jz .ncol
    push rax
    mov eax, edx
    call conv
    mov edx, eax
    pop rax
    mov [rdi + rax * 4], edx
.ncol:
    inc ecx
    jmp .col
.nrow:
    inc ebx
    jmp .row
.done:
    RESTORE
    ret

; R15 = image: tile it over EAX x, EBX y, ECX w, EDX h (clipped to the
; screen), anchored at the screen origin
ks_tile_at:
    SAVE
    test r15, r15
    jz .done
    mov r8d, eax
    mov r9d, ebx
    lea r10d, [eax + ecx]
    cmp r10d, [fb_w]
    jle .w
    mov r10d, [fb_w]
.w:
    lea r11d, [ebx + edx]
    cmp r11d, [fb_h]
    jle .h
    mov r11d, [fb_h]
.h:
    mov ebx, r9d
.row:
    cmp ebx, r11d
    jge .done
    mov eax, ebx
    xor edx, edx
    div dword [r15 + 4]
    mov eax, edx
    imul eax, [r15]
    lea rsi, [r15 + 8 + rax * 4]  ; pattern row
    mov eax, r8d
    call pixel_addr
    mov ecx, r8d
.col:
    cmp ecx, r10d
    jge .nrow
    mov eax, ecx
    xor edx, edx
    div dword [r15]
    mov eax, [rsi + rdx * 4]
    call conv
    stosd
    inc ecx
    jmp .col
.nrow:
    inc ebx
    jmp .row
.done:
    RESTORE
    ret

; ---- drawing the desktop with the scheme ---------------------------------------

ks_draw_desktop:
    SAVE
    xor eax, eax
    xor ebx, ebx
    mov ecx, [fb_w]
    mov edx, [fb_h]
    mov r15, [ks_desk]
    test r15, r15
    jz .solid
    call ks_tile_at
    jmp .done
.solid:
    mov esi, [ks_desk_col]
    call fill_rect
.done:
    RESTORE
    ret

; EAX x0, ECX x1 (columns to draw), EBX y, EDX height, R8D = 0 menu bar,
; 1 status bar: the bar's background
ks_bar:
    SAVE
    mov [ks_clip_x0], eax
    mov [ks_clip_x1], ecx
    mov r12d, ebx
    mov r13d, edx
    mov rax, [ks_menu]
    mov r14d, [ks_menu_c]
    test r8d, r8d
    jz .img
    cmp qword [ks_plac], 0
    je .img
    mov rax, [ks_plac]
    mov r14d, [ks_plac_c]
.img:
    test rax, rax
    jz .pattern
    mov r15, rax
    mov eax, r14d               ; rows: corner, tiled middle, corner
    mov ebx, [r15 + 4]
    sub ebx, r14d
    mov edx, [r15 + 4]
    call ks_segs3
    mov rdi, [ks_ws]
    add rdi, WS_ROWMAP
    mov edx, r13d
    xor ecx, ecx
    call ks_map
    mov eax, r14d               ; columns the same way, over the whole width
    mov ebx, [r15]
    sub ebx, r14d
    mov edx, [r15]
    call ks_segs3
    mov rdi, [ks_ws]
    add rdi, WS_COLT
    mov edx, [fb_w]
    xor ecx, ecx
    call ks_map
    mov dword [ks_split_t], 0x7FFFFFFF
    mov dword [ks_split_b], 0x7FFFFFFF
    mov eax, [ks_clip_x0]       ; solid under it (corners may be transparent)
    mov ebx, r12d
    mov ecx, [ks_clip_x1]
    sub ecx, eax
    mov edx, r13d
    mov esi, [ks_desk_col]
    call fill_rect
    mov rax, r15
    xor r8d, r8d
    mov r9d, r12d
    mov r10d, [fb_w]
    mov r11d, r13d
    call ks_blit
    jmp .done
.pattern:                       ; older schemes: a pattern, with corners
    mov eax, [ks_clip_x0]
    mov ebx, r12d
    mov ecx, [ks_clip_x1]
    sub ecx, eax
    mov edx, r13d
    mov r15, [ks_menu_pat]
    test r15, r15
    jz .plain
    call ks_tile_at
    jmp .corners
.plain:
    mov esi, [ks_menu_col]
    call fill_rect
    test r8d, r8d               ; a dividing line, as on a Mac
    jnz .top_line
    lea ebx, [r12d + r13d - 1]
    jmp .line
.top_line:
    mov ebx, r12d
.line:
    mov edx, 1
    xor esi, esi
    call fill_rect
.corners:
    mov r15, [ks_menu_ovl]
    test r15, r15
    jz .done
    test r8d, r8d
    jnz .done
    mov r14d, [r15]             ; left half at the left, right half at the right
    shr r14d, 1
    xor eax, eax
    mov ebx, r12d
    xor ecx, ecx
    mov edx, r14d
    call ks_put_part
    mov ecx, r14d
    mov edx, [r15]
    mov eax, [fb_w]
    sub eax, edx
    add eax, ecx
    call ks_put_part
.done:
    mov dword [ks_clip_x0], 0
    mov eax, [fb_w]
    mov [ks_clip_x1], eax
    RESTORE
    ret

; R15 = image: draw its columns ECX..EDX-1 at EAX, EBX (transparent skipped,
; clipped to ks_clip_x0/x1)
ks_put_part:
    SAVE
    mov r8d, eax
    mov r9d, ebx
    mov r10d, ecx
    mov r11d, edx
    xor r12d, r12d              ; row
.row:
    cmp r12d, [r15 + 4]
    jae .done
    lea ebx, [r9d + r12d]
    cmp ebx, [fb_h]
    jae .done
    mov ecx, r10d
.col:
    cmp ecx, r11d
    jae .nrow
    mov eax, r12d
    imul eax, [r15]
    add eax, ecx
    mov edx, [r15 + 8 + rax * 4]
    test edx, 0xFF000000
    jz .n
    lea eax, [r8d + ecx]
    sub eax, r10d
    cmp eax, [ks_clip_x0]
    jl .n
    cmp eax, [ks_clip_x1]
    jge .n
    push rax
    call pixel_addr
    pop rax
    mov eax, edx
    call conv
    mov [rdi], eax
.n:
    inc ecx
    jmp .col
.nrow:
    inc r12d
    jmp .row
.done:
    RESTORE
    ret

; RAX = image: draw all of it at ECX, EDX (transparent pixels skipped)
ks_put:
    test rax, rax
    jz .r
    push rax
    push rbx
    push rcx
    push rdx
    push r15
    mov r15, rax
    mov eax, ecx
    mov ebx, edx
    xor ecx, ecx
    mov edx, [r15]
    call ks_put_part
    pop r15
    pop rdx
    pop rcx
    pop rbx
    pop rax
.r:
    ret

; EAX x, EBX y -> EAX = the back buffer's pixel there as 0xRRGGBB
ks_peek:
    push rdi
    call pixel_addr
    mov eax, [rdi]
    call conv                   ; (its own inverse)
    pop rdi
    ret

; Window frame drawn with the scheme. Same arguments as frame:
; EAX x, EBX y, ECX w, EDX h, RSI title, EDI 1 = focused.
; The content area is (x + 6, y + 30) to (x + w - 6, y + h - 8), as in the
; built-in look, so the panels' contents line up either way.
ks_frame:
    SAVE
    mov dword [ks_clip_x0], 0
    mov r8d, [fb_w]
    mov [ks_clip_x1], r8d
    add eax, 6
    mov [kf_cx], eax
    add ebx, 30
    mov [kf_cy], ebx
    sub ecx, 12
    mov [kf_cw], ecx
    sub edx, 38
    mov [kf_ch], edx
    mov [kf_title], rsi
    mov [kf_focus], edi
    mov rdx, rsi
    call g_strlen
    shl ecx, 3
    mov [kf_tw], ecx            ; title width in pixels
    cmp dword [ks_kind], 1
    jne .old
    call ks_frame_new
    jmp .content
.old:
    call ks_frame_old
.content:
    mov eax, [kf_cx]
    mov ebx, [kf_cy]
    mov ecx, [kf_cw]
    mov edx, [kf_ch]
    mov esi, [tc_panel]
    call fill_rect
    mov rdx, [kf_title]         ; the title, readable on what is behind it
    mov ecx, [kf_tmax]
    cmp ecx, 0
    jle .done
    mov eax, [kf_tw]
    shr eax, 3
    cmp eax, ecx
    jbe .tl
    mov eax, ecx
.tl:
    mov r12d, eax               ; characters shown
    shl eax, 3
    mov ecx, [kf_tx]
    shr eax, 1
    sub ecx, eax                ; left edge for centring
    mov r13d, ecx
    mov eax, [kf_tx]
    mov ebx, [kf_ty]
    add ebx, 8
    call ks_peek
    mov ebx, eax
    push rbx
    mov eax, 0x000000
    call ks_fixtext
    pop rbx
    cmp dword [kf_focus], 0
    jne .tc
    mov esi, eax                ; inactive: halfway to the background
    mov edi, ebx
    mov eax, 110
    call lerp
.tc:
    mov esi, eax
    mov eax, r13d
    mov ebx, [kf_ty]
    mov ecx, r12d
    call text_n
.done:
    RESTORE
    ret

ks_frame_new:
    SAVE
    mov r15, [ks_win_a]
    cmp dword [kf_focus], 0
    jne .img
    mov r15, [ks_win_i]
.img:
    mov eax, [kf_cx]            ; outer rectangle from the content rectangle
    sub eax, [ks_ct_l]
    mov [kf_ox], eax
    mov eax, [kf_cy]
    sub eax, [ks_ct_t]
    mov [kf_oy], eax
    mov eax, [r15]
    sub eax, [ks_ct_r]
    add eax, [ks_ct_l]
    add eax, [kf_cw]
    mov [kf_ow], eax
    mov eax, [r15 + 4]
    sub eax, [ks_ct_b]
    add eax, [ks_ct_t]
    add eax, [kf_ch]
    mov [kf_oh], eax
    ; rows
    lea rsi, [ks_list_left]
    mov ecx, [ks_n_left]
    mov edx, [r15 + 4]
    call ks_segs_list
    test ebx, ebx
    jnz .rows
    mov eax, [ks_ct_t]
    mov ebx, [ks_ct_b]
    mov edx, [r15 + 4]
    call ks_segs3
.rows:
    mov rdi, [ks_ws]
    add rdi, WS_ROWMAP
    mov edx, [kf_oh]
    xor ecx, ecx
    call ks_map
    ; middle columns
    mov eax, [ks_ct_l]
    mov ebx, [ks_ct_r]
    mov edx, [r15]
    call ks_segs3
    mov rdi, [ks_ws]
    add rdi, WS_COLM
    mov edx, [kf_ow]
    xor ecx, ecx
    call ks_map
    ; bottom columns
    lea rsi, [ks_list_bot]
    mov ecx, [ks_n_bot]
    mov edx, [r15]
    call ks_segs_list
    test ebx, ebx
    jnz .bot
    mov eax, [ks_ct_l]
    mov ebx, [ks_ct_r]
    mov edx, [r15]
    call ks_segs3
.bot:
    mov rdi, [ks_ws]
    add rdi, WS_COLB
    mov edx, [kf_ow]
    xor ecx, ecx
    call ks_map
    ; top columns, with room for the title
    lea rsi, [ks_list_top]
    mov ecx, [ks_n_top]
    mov edx, [r15]
    call ks_segs_list
    test ebx, ebx
    jnz .top
    mov eax, [ks_ct_l]
    mov ebx, [ks_ct_r]
    mov edx, [r15]
    call ks_segs3
.top:
    mov rdi, [ks_ws]
    add rdi, WS_COLT
    mov edx, [kf_ow]
    mov ecx, [kf_tw]
    add ecx, 16
    call ks_map
    mov eax, [ks_ct_t]
    mov [ks_split_t], eax
    mov eax, [ks_ct_b]
    mov [ks_split_b], eax
    mov rax, r15
    mov r8d, [kf_ox]
    mov r9d, [kf_oy]
    mov r10d, [kf_ow]
    mov r11d, [kf_oh]
    call ks_blit
    ; where the title goes
    mov eax, [ks_title_w]
    test eax, eax
    jz .no_slot
    sub eax, 8
    shr eax, 3
    mov [kf_tmax], eax
    mov eax, [ks_title_w]
    shr eax, 1
    add eax, [ks_title_x]
    jmp .tx
.no_slot:
    mov eax, [kf_ow]
    sub eax, 120
    shr eax, 3
    mov [kf_tmax], eax
    mov eax, [kf_ow]
    shr eax, 1
.tx:
    add eax, [kf_ox]
    mov [kf_tx], eax
    mov eax, [ks_ct_t]          ; title row: middle of the title rectangle
    shr eax, 1
    cmp dword [ks_has_title], 0
    je .ty
    mov eax, [ks_tt_t]
    add eax, [ks_tt_b]
    shr eax, 1
.ty:
    sub eax, 8                  ; text row, kept inside the visible
    mov ecx, [kf_oh]            ; (not see-through) part of the picture
    sub ecx, 16
    sub ecx, [ks_marg + 12]
    cmp eax, ecx
    jle .ty_hi
    mov eax, ecx
.ty_hi:
    cmp eax, [ks_marg + 4]
    jge .ty_lo
    mov eax, [ks_marg + 4]
.ty_lo:
    add eax, [kf_oy]
    mov [kf_ty], eax
    RESTORE
    ret

; Older schemes (and colour-only ones): an outline, a title bar with the
; scheme's stripes and close box, a border in the title bar's colour
; -> EAX = title bar height of an older scheme's frame
ks_old_tbar:
    push rcx
    mov eax, 16
    mov rcx, [ks_stripes]
    test rcx, rcx
    jz .s
    cmp [rcx + 4], eax
    jbe .s
    mov eax, [rcx + 4]
.s:
    mov rcx, [ks_close_a]       ; both close boxes must fit
    test rcx, rcx
    jz .c
    cmp [rcx + 4], eax
    jbe .c
    mov eax, [rcx + 4]
.c:
    mov rcx, [ks_close_i]
    test rcx, rcx
    jz .ci
    cmp [rcx + 4], eax
    jbe .ci
    mov eax, [rcx + 4]
.ci:
    add eax, 4
    cmp eax, KS_TBAR_MAX
    jbe .r
    mov eax, KS_TBAR_MAX
.r:
    pop rcx
    ret

ks_frame_old:
    SAVE
    call ks_old_tbar
    mov r15d, eax
    mov eax, [kf_cx]
    sub eax, 2
    mov [kf_ox], eax
    mov eax, [kf_cw]
    add eax, 4
    mov [kf_ow], eax
    mov eax, [kf_cy]
    sub eax, r15d
    sub eax, 2
    mov [kf_oy], eax
    mov eax, [kf_ch]
    add eax, r15d
    add eax, 4
    mov [kf_oh], eax
    mov r14d, [ks_band_a]
    mov r13, [ks_close_a]
    cmp dword [kf_focus], 0
    jne .act
    mov r14d, [ks_band_i]
    mov r13, [ks_close_i]
.act:
    mov eax, [kf_ox]            ; outline
    mov ebx, [kf_oy]
    mov ecx, [kf_ow]
    mov edx, [kf_oh]
    mov esi, [ks_fc]
    call fill_rect
    inc eax                     ; border and title bar
    inc ebx
    sub ecx, 2
    sub edx, 2
    mov esi, r14d
    call fill_rect
    mov edx, r15d
    mov r12d, ebx               ; title bar top
    cmp dword [kf_focus], 0
    je .sep
    mov rax, [ks_stripes]       ; stripes along the title bar
    test rax, rax
    jz .sep
    mov ecx, [rax + 4]          ; stripe height, at most the bar's
    lea edx, [r15d - 2]
    cmp ecx, edx
    jbe .sh
    mov ecx, edx
.sh:
    push rcx
    mov edx, r15d
    sub edx, ecx
    sar edx, 1
    add edx, r12d
    pop rcx
    push r15
    mov r15, rax
    mov eax, [kf_ox]
    add eax, 4
    mov ebx, edx
    mov edx, ecx
    mov ecx, [kf_ow]
    sub ecx, 8
    push rbx
    push rax
    push rcx
    mov r8d, eax                ; tile anchored at the bar, transparent kept
    call ks_tile_alpha
    pop rcx
    pop rax
    pop rbx
    pop r15
.sep:
    mov eax, [kf_ox]            ; line under the title bar
    inc eax
    lea ebx, [r12d + r15d]
    mov ecx, [kf_ow]
    sub ecx, 2
    mov edx, 1
    mov esi, [ks_fc]
    call fill_rect
    mov rax, r13                ; close box, if it fits in the bar
    test rax, rax
    jz .nobox
    mov ecx, [rax + 4]
    cmp ecx, r15d
    ja .nobox
    mov ecx, [kf_ox]
    add ecx, 8
    mov edx, r15d
    sub edx, [rax + 4]
    sar edx, 1
    add edx, r12d
    call ks_put
    jmp .title
.nobox:
    mov eax, [kf_ox]            ; a plain box
    add eax, 8
    mov ebx, r15d
    sub ebx, 11
    shr ebx, 1
    add ebx, r12d
    mov ecx, 11
    mov edx, 11
    mov esi, [ks_fc]
    call fill_rect
    inc eax
    inc ebx
    sub ecx, 2
    sub edx, 2
    mov esi, r14d
    call fill_rect
.title:
    mov eax, [kf_ow]            ; centred title on a clear patch
    sub eax, 80
    shr eax, 3
    mov [kf_tmax], eax
    mov eax, [kf_ow]
    shr eax, 1
    add eax, [kf_ox]
    mov [kf_tx], eax
    mov eax, r15d
    sub eax, 16
    sar eax, 1
    add eax, r12d
    mov [kf_ty], eax
    mov eax, [kf_tw]
    mov ecx, [kf_tmax]
    shl ecx, 3
    cmp eax, ecx
    jbe .pw
    mov eax, ecx
.pw:
    add eax, 16
    mov ecx, eax
    shr eax, 1
    neg eax
    add eax, [kf_tx]
    mov ebx, r12d
    mov edx, r15d
    mov esi, r14d
    call fill_rect
    RESTORE
    ret

; R15 = image: tile it over EAX x, EBX y, ECX w, EDX h, anchored at R8D, EBX,
; skipping transparent pixels
ks_tile_alpha:
    SAVE
    mov r9d, ebx
    lea r10d, [eax + ecx]
    lea r11d, [ebx + edx]
    mov r12d, eax
.row:
    cmp ebx, r11d
    jge .done
    cmp ebx, [fb_h]
    jge .done
    mov eax, ebx
    sub eax, r9d
    xor edx, edx
    div dword [r15 + 4]
    mov eax, edx
    imul eax, [r15]
    lea rsi, [r15 + 8 + rax * 4]
    mov ecx, r12d
.col:
    cmp ecx, r10d
    jge .nrow
    cmp ecx, [fb_w]
    jge .nrow
    mov eax, ecx
    sub eax, r8d
    xor edx, edx
    div dword [r15]
    mov eax, [rsi + rdx * 4]
    test eax, 0xFF000000
    jz .n
    call conv
    push rax
    mov eax, ecx
    call pixel_addr
    pop rax
    mov [rdi], eax
.n:
    inc ecx
    jmp .col
.nrow:
    inc ebx
    jmp .row
.done:
    RESTORE
    ret

; =============================================================================
;  Kaleidoscope schemes, part 4: loading a scheme file, the "theme" command,
;  and the desktop parts drawn with a scheme
; =============================================================================

; RSI = name (ASCII, zero-terminated) -> ZF=1 if it ends in .sit, .hqx,
; .sea or .rsrc (files that may hold Kaleidoscope schemes)
ks_scheme_ext:
    push rax
    push rcx
    xor ecx, ecx
.l:
    cmp byte [rsi + rcx], 0
    je .e
    inc ecx
    jmp .l
.e:
    cmp ecx, 5
    jb .no
    mov eax, [rsi + rcx - 4]
    or eax, 0x20202000
    cmp eax, '.sit'
    je .r
    cmp eax, '.hqx'
    je .r
    cmp eax, '.sea'
    je .r
    cmp eax, 'rsrc'
    jne .no
    cmp byte [rsi + rcx - 5], '.'
    jmp .r
.no:
    or ecx, 1                   ; ZF=0
.r:
    pop rcx
    pop rax
    ret

; RSI = the first bytes of a file, RCX = how many -> CF=1 unless it looks
; like something a scheme can be in (StuffIt, BinHex, MacBinary,
; AppleSingle / AppleDouble with a resource fork, a plain resource fork)
ks_sniff:
    SAVE
    cmp rcx, 16
    jb .no
    cmp dword [rsi], 'SIT!'
    je .yes
    cmp dword [rsi], 'Stuf'
    jne .n5
    cmp dword [rsi + 4], 'fIt '
    je .yes
.n5:
    BE32 eax, [rsi]
    cmp eax, 0x00051600
    je .apple
    cmp eax, 0x00051607
    je .apple
    cmp eax, 256                ; plain resource fork: data at 256
    jne .nfork
    BE32 eax, [rsi + 4]
    cmp eax, 256
    ja .yes
.nfork:
    cmp rcx, 128
    jb .hqx
    cmp byte [rsi], 0           ; MacBinary
    jne .hqx
    movzx eax, byte [rsi + 1]
    test eax, eax
    jz .hqx
    cmp eax, 63
    ja .hqx
    cmp byte [rsi + 74], 0
    jne .hqx
    cmp byte [rsi + 82], 0
    je .yes
.hqx:                           ; "(This file must be converted with BinHex"
    mov rdx, rcx
    cmp rdx, 2048
    jbe .h
    mov edx, 2048
.h:
    sub rdx, 10
    jbe .no
    xor ebx, ebx
.hl:
    cmp dword [rsi + rbx], '(Thi'
    jne .hn
    cmp dword [rsi + rbx + 4], 's fi'
    je .yes
.hn:
    inc rbx
    cmp rbx, rdx
    jb .hl
    jmp .no
.apple:                         ; needs a resource fork with something in it
    BE16 edx, [rsi + 24]
    lea rbx, [rsi + 26]
    lea r8, [rsi + rcx]
.ae:
    test edx, edx
    jz .no
    lea rax, [rbx + 12]
    cmp rax, r8
    ja .no
    BE32 eax, [rbx]
    cmp eax, 1                  ; a data fork can hold an archive
    je .yes
    cmp eax, 2
    jne .an
    BE32 eax, [rbx + 8]
    cmp eax, 512                ; empty forks are 286 bytes
    ja .yes
.an:
    add rbx, 12
    dec edx
    jmp .ae
.yes:
    RESTORE
    clc
    ret
.no:
    RESTORE
    stc
    ret

; RSI = full path of a scheme file, ks_want = which scheme in it (0 = first).
; CF=0: the scheme is in use; RAX = message ("Scheme: NAME (2 of 7)").
; CF=1: RAX = why not. The look in use stays as it was.
ks_apply_path:
    SAVE
    mov r12, rsi
    call ks_need_ws
    jc .nomem
    cmp qword [ks_pool], 0
    jne .pool
    mov ecx, KS_POOL_SIZE
    call ks_alloc
    mov [ks_pool], rax
    test rax, rax
    jz .nomem
.pool:
    mov rsi, r12
    call resolve_path
    jc .notfound
    test dword [res_attr], 0x10
    jnz .notscheme
    lea rsi, [canon_buf]
    lea rdi, [ks_new_path]
    mov ecx, PATH_MAX - 1
    rep movsb
    mov byte [rdi], 0
    mov rcx, [res_size]
    cmp rcx, 16
    jb .notscheme
    cmp rcx, KS_MAX_FILE
    ja .toobig
    mov [ks_filecap], rcx
    mov [ks_filelen], rcx
    call ks_alloc
    test rax, rax
    jz .nomem
    mov [ks_file], rax
    mov rdi, rax
    mov r13, [ks_filelen]       ; bytes still to read
    mov eax, [res_cluster]
    mov rdx, [res_size]
    call stream_start
.read:
    test r13, r13
    jz .loaded
    call stream_next
    jc .io
    test rcx, rcx
    jz .loaded
    cmp rcx, r13
    jbe .cp
    mov rcx, r13
.cp:
    sub r13, rcx
    mov rsi, [clus_buf]
    rep movsb
    jmp .read
.loaded:
    sub [ks_filelen], r13
    call .default_name
    mov rsi, [ks_file]
    mov rcx, [ks_filelen]
    call ks_unwrap
    setc r15b
    mov r14, rax
    call .free_file
    test r15b, r15b
    jnz .fail
    mov rbx, [ks_fork]          ; try the new fork, keep the old one for now
    mov r13, [ks_flen]
    mov rax, [ks_newfork]
    mov [ks_fork], rax
    mov rax, [ks_newlen]
    mov [ks_flen], rax
    mov qword [ks_newfork], 0
    mov eax, 'cicn'
    call ks_has_type
    jnc .is_scheme
    mov eax, 'ppat'
    call ks_has_type
    jnc .is_scheme
    mov eax, 'wnd#'
    call ks_has_type
    jnc .is_scheme
    mov eax, 'dctb'
    call ks_has_type
    jnc .is_scheme
    mov rax, [ks_fork]          ; a resource fork, but not a scheme
    mov rcx, [ks_flen]
    call ks_free
    mov [ks_fork], rbx
    mov [ks_flen], r13
    jmp .notscheme
.is_scheme:
    mov rax, rbx
    mov rcx, r13
    call ks_free
    call ks_build
    mov byte [ks_on], 1
    lea rsi, [ks_new_path]
    lea rdi, [ks_cur_path]
    mov ecx, PATH_MAX
    rep movsb
    lea rsi, [ks_name]          ; what is in use, kept apart from later tries
    lea rdi, [ks_cur_name]
    mov ecx, 64
    rep movsb
    mov eax, [ks_want]
    mov [ks_want_cur], eax
    mov eax, [ks_nfound]
    mov [ks_nfound_cur], eax
    call ks_make_msg
    RESTORE
    lea rax, [ks_msg]
    clc
    ret
.io:
    call .free_file
    lea r14, [s_ks_io]
    jmp .fail
.notfound:
    lea r14, [s_ks_notfound]
    jmp .fail
.toobig:
    lea r14, [s_ks_toobig]
    jmp .fail
.nomem:
    lea r14, [s_ks_nomem]
    jmp .fail
.notscheme:
    lea r14, [s_ks_notscheme]
.fail:
    mov [ks_last_err], r14
    RESTORE
    mov rax, [ks_last_err]
    stc
    ret
.free_file:
    mov rax, [ks_file]
    mov rcx, [ks_filecap]
    call ks_free
    mov qword [ks_file], 0
    ret
; the file's own name, until the archive says better
.default_name:
    lea rsi, [ks_new_path]
    mov rdx, rsi
.dn:
    lodsb
    test al, al
    jz .dn_end
    cmp al, '/'
    jne .dn
    mov rdx, rsi
    jmp .dn
.dn_end:
    lea rcx, [rsi - 1]
    sub rcx, rdx                ; name length
    cmp word [rdx], '._'
    jne .dn_ext
    add rdx, 2
    sub rcx, 2
.dn_ext:                        ; drop an extension of up to 4 letters
    mov eax, 5
.dn_dot:
    cmp rcx, rax
    jbe .dn_next
    mov r8, rcx
    sub r8, rax
    cmp byte [rdx + r8], '.'
    je .dn_cut
.dn_next:
    dec eax
    cmp eax, 2
    jae .dn_dot
    jmp .dn_set
.dn_cut:
    mov rcx, r8
.dn_set:
    mov rsi, rdx
    call ks_set_name
    ret

; ks_msg = "Scheme: NAME" plus " (I of N)" when the file holds several
ks_make_msg:
    SAVE
    lea rdi, [ks_msg]
    lea rsi, [s_ks_scheme]
    call .cat
    lea rsi, [ks_cur_name]
    call .cat
    cmp dword [ks_nfound_cur], 1
    jbe .end
    mov al, ' '
    stosb
    mov al, '('
    stosb
    mov eax, [ks_want_cur]
    inc eax
    call itoa_dec
    lea rsi, [s_of]
    call .cat
    mov eax, [ks_nfound_cur]
    call itoa_dec
    mov al, ')'
    stosb
.end:
    mov byte [rdi], 0
    RESTORE
    ret
.cat:
    lodsb
    test al, al
    jz .c_end
    stosb
    jmp .cat
.c_end:
    ret

; Back to AsmOS's own look
ks_reset:
    push rcx
    push rsi
    push rdi
    lea rsi, [tc_defaults]
    lea rdi, [tc_first]
    mov ecx, tc_last - tc_first
    rep movsb
    mov byte [ks_on], 0
    pop rdi
    pop rsi
    pop rcx
    ret

; Same as ks_apply_path, but entries of an archive that are not schemes
; (folder icons, add-ons) are passed over for the next one
ks_apply_skip:
    push rsi
.try:
    mov rsi, [rsp]
    call ks_apply_path
    jnc .r
    lea rsi, [s_ks_notscheme]
    cmp rax, rsi
    jne .fail
    mov esi, [ks_want]
    inc esi
    cmp esi, [ks_nfound]
    jae .fail
    mov [ks_want], esi
    jmp .try
.fail:
    stc
.r:
    pop rsi
    ret

; RSI = full path: apply the next scheme of that file if it is the one in
; use, else its first. Same results as ks_apply_path.
ks_cycle_path:
    push rdi
    mov dword [ks_want], 0
    cmp byte [ks_on], 0
    je .go
    lea rdi, [ks_cur_path]
    call str_icmp
    jne .go
    mov edi, [ks_want_cur]
    inc edi
    mov [ks_want], edi
.go:
    pop rdi
    call ks_apply_skip
.r:
    ret

; ---- "theme" command ---------------------------------------------------------
;   theme              what is in use
;   theme FILE [N]     use the first (or Nth) scheme in FILE
;   theme off          back to the built-in look
cmd_theme:
    cmp byte [rsi], 0
    je .status
    lea rdi, [ks_arg]
    xor ecx, ecx
.w:
    mov al, [rsi]
    test al, al
    jz .wd
    cmp al, ' '
    je .wd
    cmp ecx, PATH_MAX - 1
    jae .ws
    mov [rdi + rcx], al
    inc ecx
.ws:
    inc rsi
    jmp .w
.wd:
    mov byte [rdi + rcx], 0
.sp:
    cmp byte [rsi], ' '
    jne .num
    inc rsi
    jmp .sp
.num:
    xor edx, edx                ; optional number, counting from 1
.nd:
    movzx eax, byte [rsi]
    sub eax, '0'
    cmp eax, 9
    ja .nend
    imul edx, 10
    add edx, eax
    inc rsi
    jmp .nd
.nend:
    test edx, edx
    jz .n0
    dec edx
.n0:
    mov [ks_want], edx
    lea rsi, [ks_arg]
    lea rdi, [s_ks_off]
    call str_icmp
    je .off
    lea rdi, [s_ks_default]
    call str_icmp
    je .off
    call need_mount
    jc .ret
    lea rsi, [ks_arg]
    call make_path
    lea rsi, [path_buf]
    call ks_apply_skip
    mov rsi, rax
    jc .err
    call con_puts
    mov al, 10
    call con_putc
    lea rsi, [s_ks_seegui]
    jmp con_puts
.err:
    mov eax, 0xFF7070
    call con_puts_color
    mov al, 10
    jmp con_putc
.off:
    call ks_reset
    lea rsi, [s_ks_builtin_on]
    call con_puts
    mov al, 10
    jmp con_putc
.status:
    cmp byte [ks_on], 0
    je .st_builtin
    call ks_make_msg
    lea rsi, [ks_msg]
    call con_puts
    lea rsi, [s_ks_from]
    call con_puts
    lea rsi, [ks_cur_path]
    call con_puts
    mov al, 10
    call con_putc
    jmp .usage
.st_builtin:
    lea rsi, [s_ks_builtin]
    call con_puts
.usage:
    lea rsi, [s_ks_usage]
    jmp con_puts
.ret:
    ret

; ---- desktop parts drawn with the scheme ----------------------------------------

ks_topbar:
    SAVE
    xor eax, eax
    mov ecx, [fb_w]
    xor ebx, ebx
    mov edx, TOPBAR_H
    xor r8d, r8d
    call ks_bar
    mov eax, 14                 ; the brand in bold, then the menu
    mov ebx, 8
    lea rdx, [s_g_brand]
    mov esi, [ks_menu_text]
    mov ecx, 40
    call text_n
    inc eax
    call text_n
    mov eax, 70
    lea rdx, [s_g_menu]
    mov ecx, [fb_w]
    sub ecx, 70 + 330
    shr ecx, 3
    call text_n
    RESTORE
    ret

ks_botbar:
    SAVE
    xor eax, eax
    mov ecx, [fb_w]
    mov ebx, [fb_h]
    sub ebx, BOTBAR_H
    mov edx, BOTBAR_H
    mov r8d, 1
    call ks_bar
    mov r12d, [fb_w]            ; room for text, in characters
    sub r12d, 24
    shr r12d, 3
    mov rdx, [g_msg]            ; message on the right
    test rdx, rdx
    jz .hints
    call g_strlen
    cmp ecx, r12d
    jbe .ml
    mov ecx, r12d
.ml:
    mov r13d, ecx
    lea eax, [ecx * 8]
    neg eax
    add eax, [fb_w]
    sub eax, 14
    mov ebx, [fb_h]
    sub ebx, BOTBAR_H - 6
    mov esi, [ks_status_text]
    call text_n
    sub r12d, r13d
    sub r12d, 3
    jle .done
.hints:
    lea rdx, [s_g_hints]
    cmp byte [g_view], 0
    je .h
    lea rdx, [s_g_vhints]
.h:
    mov eax, 12
    mov ebx, [fb_h]
    sub ebx, BOTBAR_H - 6
    mov esi, [ks_status_text]
    mov ecx, r12d
    call text_n
.done:
    RESTORE
    ret

; The date and time at the right end of the menu bar
ks_clockbar:
    SAVE
    call begin_draw
    mov eax, [fb_w]
    sub eax, 8 * 8 + 24
    mov r12d, eax               ; time x
    lea rdx, [g_dstr]
    call g_strlen
    lea eax, [ecx * 8 + 14]
    neg eax
    add eax, r12d
    mov r14d, eax               ; date x
    lea r13d, [eax - 4]
    mov eax, r13d
    mov ecx, [fb_w]
    xor ebx, ebx
    mov edx, TOPBAR_H
    xor r8d, r8d
    call ks_bar
    mov eax, r14d
    mov ebx, 8
    lea rdx, [g_dstr]
    mov esi, [ks_menu_text]
    mov ecx, 20
    call text_n
    lea eax, [r12d + 6]
    lea rdx, [g_tstr]
    mov ecx, 8
    call text_n
    mov eax, r13d
    xor ebx, ebx
    mov ecx, [fb_w]
    sub ecx, eax
    mov edx, TOPBAR_H
    call end_draw
    RESTORE
    ret

; ---- launcher entries for schemes ------------------------------------------------

; The selected launcher entry is a scheme file (or the built-in look):
; Enter applies it, Enter again goes to the next scheme in the same file.
ks_gui_entry:
    SAVE
    mov eax, [g_psel]
    imul r12, rax, G_PENT
    add r12, [g_progs]
    cmp byte [r12 + G_PKIND], PK_BUILTIN
    je .builtin
    call .loading
    mov rsi, r12
    jmp .apply
; RSI = name of a scheme file in the current folder (from the file list)
.file:
    SAVE
    call make_path
    call .loading
    lea rsi, [path_buf]
    jmp .apply
.loading:
    lea rax, [s_ks_loading]     ; this can take a moment
    mov [g_msg], rax
    call begin_draw
    call draw_bottombar
    xor eax, eax
    mov ebx, [fb_h]
    sub ebx, BOTBAR_H
    mov ecx, [fb_w]
    mov edx, BOTBAR_H
    call end_draw
    ret
.apply:
    call ks_cycle_path
    mov [g_msg], rax
    jmp .relayout
.builtin:
    call ks_reset
    lea rax, [s_ks_builtin_on]
    mov [g_msg], rax
.relayout:
    call gui_layout
    mov eax, [g_flrows]         ; keep the selections in view
    mov ecx, [g_sel]
    sub ecx, eax
    inc ecx
    cmp ecx, [g_top]
    jle .f_ok
    mov [g_top], ecx
.f_ok:
    mov eax, [g_plrows]
    mov ecx, [g_psel]
    sub ecx, eax
    inc ecx
    cmp ecx, [g_ptop]
    jle .p_ok
    mov [g_ptop], ecx
.p_ok:
    mov byte [g_redraw], 2
    RESTORE
    ret

; R10 = launcher entry -> RDX = its description
ks_entry_desc:
    cmp byte [r10 + G_PKIND], PK_BUILTIN
    je .builtin
    cmp byte [ks_on], 0
    je .other
    push rsi
    push rdi
    mov rsi, r10
    lea rdi, [ks_cur_path]
    call str_icmp
    pop rdi
    pop rsi
    jne .other
    lea rdx, [s_ks_d_current]
    cmp dword [ks_nfound_cur], 1
    jbe .r
    lea rdx, [s_ks_d_current_n]
    ret
.other:
    lea rdx, [s_ks_d_scheme]
    ret
.builtin:
    lea rdx, [s_ks_d_builtin]
    cmp byte [ks_on], 0
    jne .r
    lea rdx, [s_ks_d_builtin_on]
.r:
    ret

; A colour swatch icon for scheme entries: EAX x, EBX y
ks_icon:
    SAVE
    mov r8d, eax
    mov r9d, ebx
    mov ecx, 15
    mov edx, 15
    mov esi, 0x101010
    call fill_rect
    lea eax, [r8d + 1]
    lea ebx, [r9d + 1]
    mov ecx, 6
    mov edx, 6
    mov esi, 0xE04A3C
    call fill_rect
    add eax, 7
    mov esi, 0xF2C230
    call fill_rect
    add ebx, 7
    mov esi, 0x3C78D8
    call fill_rect
    sub eax, 7
    mov esi, 0x5CB848
    call fill_rect
    RESTORE
    ret

%ifdef KS_TEST
; ---- "kstest FOLDER": load every scheme in every file of a folder and report
; on the serial port (name, size and CRC-32 of the unpacked resource fork,
; kind of look), drawing each one. For checking the decoders against a corpus.
KST_MAX equ 8192

cmd_kstest:
    call need_mount
    jc .ret
    cmp byte [rsi], 0
    je .ret
    call resolve_arg
    jc .ret
    test dword [res_attr], 0x10
    jz .ret
    lea rsi, [canon_buf]
    lea rdi, [kst_folder]
    mov ecx, PATH_MAX
    rep movsb
    mov ecx, KST_MAX * 256
    call ks_alloc
    mov [kst_names], rax
    test rax, rax
    jz .ret
    mov dword [kst_n], 0
    mov eax, [res_cluster]
    mov rdx, [res_size]
    lea r15, [kst_cb]
    call dir_iter
    call crc_init
    mov byte [defer_flush], 0
    call ks_reset               ; the built-in look first
    lea rsi, [s_kst_builtin]
    call ser_puts
    call kst_fit
    mov al, 10
    call ser_putc
    xor r12d, r12d
.file:
    cmp r12d, [kst_n]
    jae .done
    mov dword [ks_want], 0
.scheme:
    imul r13, r12, 256
    add r13, [kst_names]
    mov rsi, r13
    call ks_apply_path
    setc bl
    mov r14, rax
    lea rsi, [s_kst_tag]
    call ser_puts
    mov rsi, r13
    call ser_puts
    mov al, 9
    call ser_putc
    mov eax, [ks_want]
    inc eax
    call ser_dec
    mov al, '/'
    call ser_putc
    mov eax, [ks_nfound]
    call ser_dec
    mov al, 9
    call ser_putc
    test bl, bl
    jnz .err
    mov rax, [ks_flen]
    call ser_dec
    mov al, 9
    call ser_putc
    mov rsi, [ks_fork]
    mov rcx, [ks_flen]
    call crc32
    call ser_hex8
    mov al, 9
    call ser_putc
    mov eax, [ks_kind]
    call ser_dec
    mov al, 9
    call ser_putc
    lea rsi, [ks_name]
    call ser_puts
    call kst_draw
    call kst_fit
    mov al, 10
    call ser_putc
    jmp .next
.err:
    lea rsi, [s_kst_err]
    call ser_puts
    mov rsi, r14
    call ser_puts
    mov al, 10
    call ser_putc
.next:
    mov eax, [ks_want]
    inc eax
    cmp eax, [ks_nfound]
    jae .next_file
    mov [ks_want], eax
    jmp .scheme
.next_file:
    inc r12d
    jmp .file
.done:
    lea rsi, [s_kst_done]
    call ser_puts
    mov rax, [kst_names]
    mov ecx, KST_MAX * 256
    call ks_free
    call ks_reset
    call draw_desktop
    call con_clear
.ret:
    ret

kst_cb:
    SAVE
    test dword [ent_attr], 0x10
    jnz .r
    mov eax, [kst_n]
    cmp eax, KST_MAX
    jae .stop
    imul rdi, rax, 256
    add rdi, [kst_names]
    lea rsi, [kst_folder]
    xor ecx, ecx
.f:
    lodsb
    test al, al
    jz .fe
    stosb
    inc ecx
    jmp .f
.fe:
    mov al, '/'
    stosb
    inc ecx
    lea rsi, [ent_name]
.n:
    lodsb
    stosb
    test al, al
    jz .ne
    inc ecx
    cmp ecx, 254
    jb .n
    mov byte [rdi], 0
.ne:
    inc dword [kst_n]
.r:
    RESTORE
    clc
    ret
.stop:
    RESTORE
    stc
    ret

; Window spacing check: lay the desktop out, draw each window alone on a
; key colour and find what it really covered. Prints, tab-separated,
; "FIT", the most any drawing reaches outside its window's outer rectangle
; (must be 0: windows are G_GAP apart) and the most room left unused on
; one side (0 = exactly G_GAP between what is drawn).
KST_KEY equ 0xFE01FE
kst_fit:
    SAVE
    call gui_layout
    xor r12d, r12d              ; worst overflow
    xor r13d, r13d              ; worst slack
    lea rsi, [g_fo]
    lea rdi, [g_fx]
    lea rdx, [s_g_files]
    mov r8d, 1
    call .one
    lea rsi, [g_co]
    lea rdi, [g_cx]
    lea rdx, [s_g_clock]
    xor r8d, r8d
    call .one
    lea rsi, [g_po]
    lea rdi, [g_px]
    lea rdx, [s_g_progs]
    xor r8d, r8d
    call .one
    lea rsi, [s_kst_fit]
    call ser_puts
    mov eax, r12d
    call ser_dec
    mov al, 9
    call ser_putc
    mov eax, r13d
    call ser_dec
    RESTORE
    ret
; RSI outer rect, RDI frame args, RDX title, R8D focus
.one:
    push rsi
    push rdx
    push r8
    xor eax, eax
    xor ebx, ebx
    mov ecx, [fb_w]
    mov edx, [fb_h]
    mov esi, KST_KEY
    call fill_rect
    pop r8
    pop rdx
    mov eax, [rdi]
    mov ebx, [rdi + 4]
    mov ecx, [rdi + 8]
    push rdx
    mov edx, [rdi + 12]
    pop rsi
    push rdi
    mov edi, r8d
    call frame
    pop rdi
    pop rsi
    mov eax, KST_KEY
    call conv
    mov r15d, eax               ; key in screen format
    mov r8d, [fb_w]             ; bounding box x0, y0, x1, y1
    mov r9d, [fb_h]
    mov r10d, -1
    mov r11d, -1
    xor ebx, ebx
.y:
    cmp ebx, [fb_h]
    jae .box
    push rdi
    xor eax, eax
    call pixel_addr
    xor ecx, ecx
.x:
    cmp ecx, [fb_w]
    jae .ny
    mov eax, [rdi + rcx * 4]
    and eax, 0xFFFFFF
    cmp eax, r15d
    je .nx
    cmp ecx, r8d
    jge .a
    mov r8d, ecx
.a:
    cmp ebx, r9d
    jge .b
    mov r9d, ebx
.b:
    cmp ecx, r10d
    jle .c
    mov r10d, ecx
.c:
    mov r11d, ebx
.nx:
    inc ecx
    jmp .x
.ny:
    pop rdi
    inc ebx
    jmp .y
.box:
    inc r10d                    ; exclusive right, bottom
    inc r11d
    mov eax, [rsi]              ; left: outer x - x0
    sub eax, r8d
    call .side
    mov eax, [rsi + 4]          ; top
    sub eax, r9d
    call .side
    mov eax, r10d               ; right: x1 - (outer x + w)
    sub eax, [rsi]
    sub eax, [rsi + 8]
    call .side
    mov eax, r11d               ; bottom
    sub eax, [rsi + 4]
    sub eax, [rsi + 12]
.side:                          ; EAX > 0 overflow, < 0 slack
    test eax, eax
    js .slack
    cmp eax, r12d
    jle .sr
    mov r12d, eax
.sr:
    ret
.slack:
    neg eax
    cmp eax, r13d
    jle .sr
    mov r13d, eax
    ret

; Draw the desktop with the scheme: two windows and both bars
kst_draw:
    SAVE
    call begin_draw
    call ks_draw_desktop
    call ks_topbar
    call ks_botbar
    mov eax, 40
    mov ebx, 70
    mov ecx, 420
    mov edx, 300
    lea rsi, [s_g_progs]
    xor edi, edi
    call frame
    mov eax, 260
    mov ebx, 220
    mov ecx, 460
    mov edx, 320
    lea rsi, [ks_name]
    mov edi, 1
    call frame
    xor eax, eax
    xor ebx, ebx
    mov ecx, [fb_w]
    mov edx, [fb_h]
    call end_draw
    RESTORE
    ret

ser_putc:                       ; AL to COM1
    push rax
    push rdx
    mov ah, al
    mov dx, 0x3FD
.wait:
    in al, dx
    test al, 0x20
    jz .wait
    mov dx, 0x3F8
    mov al, ah
    out dx, al
    pop rdx
    pop rax
    ret

ser_puts:
    push rax
    push rsi
.l:
    lodsb
    test al, al
    jz .d
    call ser_putc
    jmp .l
.d:
    pop rsi
    pop rax
    ret

ser_dec:                        ; RAX
    push rdi
    push rsi
    lea rdi, [kst_num]
    call itoa_dec
    lea rsi, [kst_num]
    call ser_puts
    pop rsi
    pop rdi
    ret

ser_hex8:                       ; EAX
    push rax
    push rcx
    push rdx
    mov edx, eax
    mov ecx, 8
.l:
    rol edx, 4
    mov eax, edx
    and eax, 15
    push rdx
    lea rdx, [hex_digits]
    mov al, [rdx + rax]
    pop rdx
    call ser_putc
    loop .l
    pop rdx
    pop rcx
    pop rax
    ret

crc_init:
    push rax
    push rcx
    push rdx
    push rdi
    lea rdi, [kst_crctab]
    xor ecx, ecx
.n:
    mov eax, ecx
    mov edx, 8
.b:
    shr eax, 1
    jnc .z
    xor eax, 0xEDB88320
.z:
    dec edx
    jnz .b
    stosd
    inc ecx
    cmp ecx, 256
    jb .n
    pop rdi
    pop rdx
    pop rcx
    pop rax
    ret

crc32:                          ; RSI, RCX -> EAX
    push rbx
    push rcx
    push rdx
    push rsi
    lea rbx, [kst_crctab]
    mov eax, -1
.l:
    test rcx, rcx
    jz .d
    movzx edx, byte [rsi]
    xor dl, al
    shr eax, 8
    xor eax, [rbx + rdx * 4]
    inc rsi
    dec rcx
    jmp .l
.d:
    not eax
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret
%endif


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
vol_handle   times MAX_VOLS dq 0
tmp_vol      dd 0
loaded_image_guid:              ; 5B1B31A1-9562-11D2-8E3F-00A0C969723B
    dd 0x5B1B31A1
    dw 0x9562, 0x11D2
    db 0x8E, 0x3F, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B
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
    dd s_c_run,      cmd_run
    dd s_c_asm,      cmd_asm
    dd s_c_gui,      cmd_gui
    dd s_c_desk,     cmd_gui
    dd s_c_theme,    cmd_theme
%ifdef KS_TEST
    dd s_c_kstest,   cmd_kstest
%endif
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
s_ar_file   db '/autorun.txt', 0
s_ar_paths  db '/programs/qwen.bin', 0, '/EFI/BOOT/programs/qwen.bin', 0
            db '/EFI/BOOT/qwen.bin', 0, '/qwen.bin', 0, 0
s_ar_none   db 'Autorun: no qwen.bin in /programs, /EFI/BOOT/programs, /EFI/BOOT or / on any FAT32 drive.', 10, 10, 0
align 8
ar_path     dq 0
s_ar_start  db 'Starting: ', 0
s_ar_hint   db '   (press a key within 3 s to stay in the terminal)', 0
s_ar_cancel db 10, 'Autorun skipped.', 10, 0
s_banner1  db 'AsmOS 1.0 for UEFI - 64-bit long mode, 100% x86 assembly (built ', __DATE__, ' ', __TIME__, ')', 10, 0
s_banner2  db 'Type "help" for a list of commands, "gui" for the desktop.', 10, 10, 0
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
           db '  asm       live assembler: type x86-64 instructions, run them', 10
           db '  run F     run an assembled program from the disk', 10
           db '  gui       desktop: file manager, clock, program launcher', 10
           db '  theme F   use a Kaleidoscope scheme (Mac OS 7-9) from file F', 10
           db '  clear     clear the terminal', 10
           db '  about     about AsmOS', 10
           db '  reboot    restart the machine', 10
           db '  shutdown  power off', 10
           db '  exit      return to the UEFI firmware', 10, 0
s_about    db 'AsmOS for UEFI: a PE32+ UEFI application written entirely in', 10
           db 'NASM, header included. Display driver on the UEFI Graphics', 10
           db 'Output Protocol framebuffer with a RAM back buffer. Its own', 10
           db 'read-only FAT32 driver (long file names included) on top of', 10
           db 'UEFI Block I/O. No C, no libraries, no linker.', 10
           db 'Desktop theme inspired by "BoilerPlate", a Kaleidoscope', 10
           db 'scheme by timechanic industries (1998).', 10, 0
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
s_c_run      db 'run', 0
s_c_asm      db 'asm', 0
s_c_quit     db 'quit', 0
s_c_regs     db 'regs', 0
s_c_stack    db 'stack', 0
s_c_reset    db 'reset', 0


; ---- user code: exceptions, program loader, live assembler ----
idt_page     dq 0
fw_idtr      dw 0
             dq 0
our_idtr     dw 0
             dq 0
exc_vector   dq 0
exc_rip      dq 0
exc_cr2      dq 0
recover_rsp  dq 0
recover_rip  dq 0
saved_flags  dq 0
host_rsp     dq 0
run_rsp      dq 0
run_exit     dq 0
run_args     dq 0
prog_base    dq 0
prog_pages   dq 0
gfx_used     db 0
ui_used      db 0
align 8
ui_ret       dq 0
ui_ret64     dq 0
lf_count     dd 0
dma_addr     dq 0
lf_addr      dq 0
lf_size      dq 0
lf_bases     times LF_MAX dq 0
lf_pages     times LF_MAX dq 0
run_name     times 256 db 0

api_table    times 32 dq 0
api_rvas:                       ; order = offsets in programs/asmos.inc
    dd api_putc, api_puts, api_print_dec, api_print_hex
    dd api_getkey, api_key, api_color, api_pixel
    dd api_rect, api_clear_screen, api_screen_size, api_sleep
    dd api_exit, api_clear_text, api_system_table, api_text_size
    dd api_load_file, api_alloc_dma, api_ui_desktop, api_ui_frame
    dd api_ui_bar, api_ui_text, api_ui_big, api_ui_flush
    dd api_ui_colors, api_key_full, api_theme_list, api_theme_apply
    dd api_image_handle, api_desktop_next, api_net_report
    dd api_net_size, api_net_read, 0

exc_vectors:
    dd 0, exc_stub_0
    dd 1, exc_stub_1
    dd 3, exc_stub_3
    dd 4, exc_stub_4
    dd 5, exc_stub_5
    dd 6, exc_stub_6
    dd 7, exc_stub_7
    dd 10, exc_stub_10
    dd 11, exc_stub_11
    dd 12, exc_stub_12
    dd 13, exc_stub_13
    dd 14, exc_stub_14
    dd 16, exc_stub_16
    dd 17, exc_stub_17
    dd 19, exc_stub_19
    dd -1, 0
exc_names:
    dd s_exc_0, s_exc_1, 0, s_exc_3, s_exc_4, s_exc_5, s_exc_6, s_exc_7
    dd 0, 0, s_exc_10, s_exc_11, s_exc_12, s_exc_13, s_exc_14, 0
    dd s_exc_16, s_exc_17, 0, s_exc_19

asm_ready    db 0
asm_dry      db 0
exec_page    dq 0
ustack_base  dq 0
ustack_top   dq 0
ureg         times 17 dq 0      ; rax rcx rdx rbx rsp rbp rsi rdi r8-r15, flags
uprev        times 17 dq 0
enc_len      dd 0
enc_buf      times ENC_MAX + 16 db 0
nops         dd 0
asm_ops      times 48 db 0
mnemonic     dq 0
mn_entry     dq 0
asm_err      dq 0
tmp_name     times 16 db 0

reg64_names  dq 'rax', 'rcx', 'rdx', 'rbx', 'rsp', 'rbp', 'rsi', 'rdi'
             dq 'r8', 'r9', 'r10', 'r11', 'r12', 'r13', 'r14', 'r15'
reg32_names  dq 'eax', 'ecx', 'edx', 'ebx', 'esp', 'ebp', 'esi', 'edi'
             dq 'r8d', 'r9d', 'r10d', 'r11d', 'r12d', 'r13d', 'r14d', 'r15d'
flag_list    db 0, 'CF', 6, 'ZF', 7, 'SF', 11, 'OF', 0xFF

%macro MN 3
    dq %1
    dd %2, %3
%endmacro
mn_table:                       ; mnemonic, handler, parameter
    MN 'add',   h_alu, 0
    MN 'or',    h_alu, 1
    MN 'adc',   h_alu, 2
    MN 'sbb',   h_alu, 3
    MN 'and',   h_alu, 4
    MN 'sub',   h_alu, 5
    MN 'xor',   h_alu, 6
    MN 'cmp',   h_alu, 7
    MN 'mov',   h_mov, 0
    MN 'test',  h_test, 0
    MN 'xchg',  h_xchg, 0
    MN 'lea',   h_lea, 0
    MN 'imul',  h_imul, 0
    MN 'not',   h_unary, 0x2F7
    MN 'neg',   h_unary, 0x3F7
    MN 'mul',   h_unary, 0x4F7
    MN 'div',   h_unary, 0x6F7
    MN 'idiv',  h_unary, 0x7F7
    MN 'inc',   h_unary, 0x0FF
    MN 'dec',   h_unary, 0x1FF
    MN 'rol',   h_shift, 0
    MN 'ror',   h_shift, 1
    MN 'rcl',   h_shift, 2
    MN 'rcr',   h_shift, 3
    MN 'shl',   h_shift, 4
    MN 'sal',   h_shift, 4
    MN 'shr',   h_shift, 5
    MN 'sar',   h_shift, 7
    MN 'push',  h_push, 0
    MN 'pop',   h_pop, 0
    MN 'bswap', h_bswap, 0
    MN 'bsf',   h_bitscan, 0xBC
    MN 'bsr',   h_bitscan, 0xBD
    MN 'nop',   h_fixed, 0x9001
    MN 'cqo',   h_fixed, 0x994802
    MN 'cdq',   h_fixed, 0x9901
    MN 'cpuid', h_fixed, 0xA20F02
    MN 'rdtsc', h_fixed, 0x310F02
    MN 'clc',   h_fixed, 0xF801
    MN 'stc',   h_fixed, 0xF901
    MN 'cmc',   h_fixed, 0xF501
    dq 0

s_exc_0  db '#DE divide error', 0
s_exc_1  db '#DB debug trap', 0
s_exc_3  db '#BP breakpoint (int3)', 0
s_exc_4  db '#OF overflow', 0
s_exc_5  db '#BR bound range exceeded', 0
s_exc_6  db '#UD invalid instruction', 0
s_exc_7  db '#NM floating point unavailable', 0
s_exc_10 db '#TS invalid TSS', 0
s_exc_11 db '#NP segment not present', 0
s_exc_12 db '#SS stack fault', 0
s_exc_13 db '#GP general protection fault', 0
s_exc_14 db '#PF page fault', 0
s_exc_16 db '#MF x87 floating point error', 0
s_exc_17 db '#AC alignment check', 0
s_exc_19 db '#XM SIMD floating point error', 0
s_exc_unknown db 'CPU exception', 0
s_exc_addr   db ', address ', 0
s_crashed    db 'Program crashed: ', 0
s_crash_at   db ' at offset ', 0
s_crash_end  db ' in the file.', 10, 0
s_exit_code  db '[exit code ', 0
s_run_usage  db 'Usage: run FILE [arguments]', 10, 0
s_not_prog   db 'Not an AsmOS program (it must start with "ASMOSPRG";', 10
             db 'build it with programs/asmos.inc).', 10, 0
s_too_big    db 'Program is too big (the limit is 1 MB).', 10, 0
s_no_mem     db 'Out of memory.', 10, 0

s_asm_intro  db 'Live assembler: type x86-64 instructions, several per line with ";".', 10
             db 'Start a line with ? to see the machine code without running it.', 10
             db 'Also: regs, stack, reset, help, exit.', 10, 0
s_asm_prompt db 'asm> ', 0
s_asm_reset  db '  Registers cleared, stack emptied.', 10, 0
s_asm_fault  db '  Exception: ', 0
s_asm_fault2 db 10, '  (registers unchanged)', 10, 0
s_asm_error  db '  Error: ', 0
s_flags      db '  flags: ', 0
s_equals     db ' = ', 0
s_paren      db '  (', 0
s_no_change  db '  (no register changed)', 10, 0
s_stack_empty db '  (stack is empty)', 10, 0
s_stack_line db '  [rsp+', 0
s_stack_mid  db ']  ', 0
s_stack_more db '  ...', 10, 0
s_stack_reset db '  The stack pointer left its stack; reset to the top.', 10, 0
s_asm_help   db 'Instructions:', 10
             db '  mov add sub adc sbb and or xor cmp test xchg lea', 10
             db '  inc dec neg not mul imul div idiv push pop', 10
             db '  shl sal shr sar rol ror rcl rcr bswap bsf bsr', 10
             db '  cqo cdq cpuid rdtsc clc stc cmc nop', 10
             db 'Operands: rax..r15, eax..r15d, numbers (42, -7, 0xff, ', "'A'), and", 10
             db '  memory like [rsp+8] or [rbx+rcx*8+16], with qword/dword if needed.', 10
             db 'Examples:', 10
             db '  mov rax, 6; mov rbx, 7; imul rax, rbx', 10
             db '  push rax; pop rcx', 10
             db '  mov rax, 100; cqo; mov rbx, 7; idiv rbx', 10
             db '  ? mov rax, [rbx+rcx*8+16]      (machine code only)', 10
             db 'Each line runs on its own, so jumps, calls and labels are not', 10
             db 'supported; use "run" for full programs.', 10, 0

s_err_long     db 'line too long', 0
s_err_syntax   db 'unexpected text after an operand', 0
s_err_expected db 'expected an instruction', 0
s_err_unknown  db 'unknown instruction (type "help")', 0
s_err_flow     db 'jumps, calls and returns need a whole program; use "run"', 0
s_err_ops      db 'too many operands', 0
s_err_number   db 'bad number', 0
s_err_operand  db 'unknown operand (labels are not supported)', 0
s_err_bracket  db 'expected [ after qword/dword', 0
s_err_mem      db 'bad memory operand; use e.g. [rbx+rcx*8+16]', 0
s_err_mem_reg  db 'addresses need 64-bit registers', 0
s_err_scale    db 'the scale must be 1, 2, 4 or 8', 0
s_err_range    db 'displacement does not fit in 32 bits', 0
s_err_index    db 'rsp cannot be an index register', 0
s_err_imm      db 'number out of range for this instruction', 0
s_err_rsp      db 'rsp is managed by the prompt; use push and pop', 0
s_err_size     db 'say qword or dword for this memory operand', 0
s_err_operands db 'this instruction does not take these operands', 0
s_err_mismatch db 'operand sizes do not match', 0
s_err_need2    db 'this instruction needs two operands', 0
s_err_need1    db 'this instruction needs one operand', 0
s_err_shift    db 'shift count must be a number or cl', 0
s_err_push64   db 'push and pop take 64-bit registers', 0
s_err_no_ops   db 'this instruction takes no operands', 0

; ---- desktop ("gui") ----
; Theme inspired by "BoilerPlate", a Kaleidoscope scheme by timechanic
; industries (1998). Colours and shapes here are original, drawn by code.
defer_flush  db 0               ; 1 = flush_rect does nothing (batch drawing)
g_buf        dq 0               ; file list entries, sort order, programs
g_order      dq 0
g_progs      dq 0
g_vbuf       dq 0               ; viewer buffer
g_count      dd 0
g_has_up     db 0
g_sel        dd 0
g_top        dd 0
g_pcount     dd 0
g_psel       dd 0
g_ptop       dd 0
want_gui     db 0               ; the program asked for the desktop next
g_focus      db 0               ; 0 = file manager, 1 = programs
g_view       db 0               ; 1 = viewer shown in the file manager
g_quit       db 0
g_schs       dq 0               ; scheme files found while scanning
g_nsch       dd 0
g_redraw     db 0               ; 1 = panels, 2 = everything
g_msg        dq 0               ; message in the bottom bar
g_vsize      dq 0
g_vtop       dq 0
g_last_sec   db 0xFF
g_seed       dd 0x2545F491
g_fo dd 0, 0, 0, 0             ; outer rectangles of the windows
g_co dd 0, 0, 0, 0
g_po dd 0, 0, 0, 0
win_il dd 0                     ; borders of the look in use
win_it dd 0
win_ir dd 0
win_ib dd 0
ks_marg dd 0, 0, 0, 0           ; see-through edges of a window picture
ks_marg_first db 0
g_fx dd 0
g_fy dd 0
g_fw dd 0
g_fh dd 0
g_cx dd 0
g_cy dd 0
g_cw dd 0
g_ch dd 0
g_px dd 0
g_py dd 0
g_pw dd 0
g_ph dd 0
g_flx dd 0
g_fly dd 0
g_flw dd 0
g_flrows dd 0
g_plx dd 0
g_ply dd 0
g_plw dd 0
g_plrows dd 0
g_vrows dd 0
g_vcols dd 0
g_ptr        dq 0               ; UEFI Simple Pointer protocol, or 0
g_ptr_tried  db 0
g_mx         dd 0
g_my         dd 0
g_mbtn       db 0
g_pstate     times 16 db 0
g_tstr       times 16 db 0
g_dstr       times 24 db 0
g_numstr     times 32 db 0
g_vname      times 64 db 0
g_args       times 64 db 0
g_want       times 260 db 0
g_runbuf     times 340 db 0
g_folder     times PATH_MAX db 0
g_saved_cwd  times PATH_MAX db 0
g_rm_cwd     times PATH_MAX db 0

ptr_guid:                       ; EFI_SIMPLE_POINTER_PROTOCOL
    dd 0x31878C87
    dw 0x0B75, 0x11D5
    db 0x9A, 0x4F, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D

plate_tints  dd 0x3B3631, 0x403830, 0x36332F, 0x45362A
pipe_profile db 65, 82, 96, 112, 130, 152, 178, 204, 226, 240, 241, 232, 214, 194, 175, 161
             db 152, 145, 141, 137, 133, 129, 124, 119, 113, 107, 100, 93, 86, 78, 69, 59
sin_table    dw 0, 107, 213, 316, 416, 512, 602, 685, 761, 828, 887, 935, 974, 1002, 1018
             dw 1024, 1018, 1002, 974, 935, 887, 828, 761, 685, 602, 512, 416, 316, 213, 107
             dw 0, -107, -213, -316, -416, -512, -602, -685, -761, -828, -887, -935, -974, -1002, -1018
             dw -1024, -1018, -1002, -974, -935, -887, -828, -761, -685, -602, -512, -416, -316, -213, -107
hour_labels  db '1',0,0,0, '2',0,0,0, '3',0,0,0, '4',0,0,0, '5',0,0,0, '6',0,0,0
             db '7',0,0,0, '8',0,0,0, '9',0,0,0, '10',0,0, '11',0,0, '12',0,0
dow_table    db 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4

cursor_bits:                    ; 0 = clear, 1 = outline, 2 = brass
    db 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    db 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0
    db 1, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0
    db 1, 2, 2, 1, 0, 0, 0, 0, 0, 0, 0
    db 1, 2, 2, 2, 1, 0, 0, 0, 0, 0, 0
    db 1, 2, 2, 2, 2, 1, 0, 0, 0, 0, 0
    db 1, 2, 2, 2, 2, 2, 1, 0, 0, 0, 0
    db 1, 2, 2, 2, 2, 2, 2, 1, 0, 0, 0
    db 1, 2, 2, 2, 2, 2, 2, 2, 1, 0, 0
    db 1, 2, 2, 2, 2, 2, 2, 2, 2, 1, 0
    db 1, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1
    db 1, 2, 2, 1, 2, 2, 1, 0, 0, 0, 0
    db 1, 2, 1, 0, 1, 2, 2, 1, 0, 0, 0
    db 1, 1, 0, 0, 1, 2, 2, 1, 0, 0, 0
    db 1, 0, 0, 0, 0, 1, 2, 2, 1, 0, 0
    db 0, 0, 0, 0, 0, 1, 2, 2, 1, 0, 0
    db 0, 0, 0, 0, 0, 0, 1, 2, 2, 1, 0
    db 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 0

g_prog_dirs  dd s_g_pd1, s_g_pd5, s_g_pd2, s_g_pd6, s_g_pd3, s_g_pd4, 0
s_g_pd5      db '/EFI/BOOT/programs/schemes', 0
s_g_pd6      db '/programs/schemes', 0
s_g_pd1      db '/EFI/BOOT/programs', 0
s_g_pd2      db '/programs', 0
s_g_pd3      db '/EFI/BOOT', 0
s_g_pd4      db 0                ; the root

; ---- generated by uefi/tools/gen-sit-tables.py (do not edit) ----
; StuffIt method 13: fixed code lengths (sets 1-5), offset code sizes,
; and the meta code used to send dynamic code lengths (low bit first).
sit13_first1:
    db 4,5,7,8,8,9,9,9,9,7,9,9,9,8,9,9
    db 9,9,9,9,9,9,9,10,9,9,10,10,9,10,9,9
    db 5,9,9,9,9,10,9,9,9,9,9,9,9,9,7,9
    db 9,8,9,9,9,9,9,9,9,9,9,9,9,9,9,9
    db 9,8,9,9,8,8,9,9,9,9,9,9,9,7,8,9
    db 7,9,9,7,7,9,9,9,9,10,9,10,10,10,9,9
    db 9,5,9,8,7,5,9,8,8,7,9,9,8,8,5,5
    db 7,10,5,8,5,8,9,9,9,9,9,10,9,9,10,9
    db 9,10,10,10,10,10,10,10,9,10,10,10,10,10,10,10
    db 9,10,10,10,10,10,10,10,10,10,10,10,10,10,10,10
    db 9,10,10,10,10,10,10,10,9,9,10,10,10,10,10,10
    db 10,10,10,10,10,10,10,10,10,10,9,10,10,10,10,10
    db 9,10,10,10,10,10,10,10,10,10,10,10,10,10,10,10
    db 10,10,10,10,10,10,10,10,10,10,10,10,10,10,10,10
    db 9,10,10,10,10,10,10,10,10,10,10,10,9,9,10,10
    db 9,10,10,10,10,10,10,10,9,10,10,10,9,10,9,5
    db 6,5,5,8,9,9,9,9,9,9,10,10,10,9,10,10
    db 10,10,10,10,10,10,10,10,10,10,10,10,10,10,10,10
    db 10,10,10,9,10,9,9,9,10,9,10,9,10,9,10,9
    db 10,10,10,9,10,9,10,10,9,9,9,6,9,9,10,9
    db 5
sit13_second1:
    db 4,5,6,6,7,7,6,7,7,7,6,8,7,8,8,8
    db 8,9,6,9,8,9,8,9,9,9,8,10,5,9,7,9
    db 6,9,8,10,9,10,8,8,9,9,7,9,8,9,8,9
    db 8,8,6,9,9,8,8,9,9,10,8,9,9,10,8,10
    db 8,8,8,8,8,9,7,10,6,9,9,11,7,8,8,9
    db 8,10,7,8,6,9,10,9,9,10,8,11,9,11,9,10
    db 9,8,9,8,8,8,8,10,9,9,10,10,8,9,8,8
    db 8,11,9,8,8,9,9,10,8,11,10,10,8,10,9,10
    db 8,9,9,11,9,11,9,10,10,11,10,12,9,12,10,11
    db 10,11,9,10,10,11,10,11,10,11,10,11,10,10,10,9
    db 9,9,8,7,6,8,11,11,9,12,10,12,9,11,11,11
    db 10,12,11,11,10,12,10,11,10,10,10,11,10,11,11,11
    db 9,12,10,12,11,12,10,11,10,12,11,12,11,12,11,12
    db 10,12,11,12,11,11,10,12,10,11,10,12,10,12,10,12
    db 10,11,11,11,10,11,11,11,10,12,11,12,10,10,11,11
    db 9,12,11,12,10,11,10,12,10,11,10,12,10,11,10,7
    db 5,4,6,6,7,7,7,8,8,7,7,6,8,6,7,7
    db 9,8,9,9,10,11,11,11,12,11,10,11,12,11,12,11
    db 12,12,12,12,11,12,12,11,12,11,12,11,13,11,12,10
    db 13,10,14,14,13,14,15,14,16,15,15,18,18,18,9,18
    db 8
sit13_off1:
    db 5,6,3,3,3,3,3,3,3,4,6
sit13_first2:
    db 4,7,7,8,7,8,8,8,8,7,8,7,8,7,9,8
    db 8,8,9,9,9,9,10,10,9,10,10,10,10,10,9,9
    db 5,9,8,9,9,11,10,9,8,9,9,9,8,9,7,8
    db 8,8,9,9,9,9,9,10,9,9,9,10,9,9,10,9
    db 8,8,7,7,7,8,8,9,8,8,9,9,8,8,7,8
    db 7,10,8,7,7,9,9,9,9,10,10,11,11,11,10,9
    db 8,6,8,7,7,5,7,7,7,6,9,8,6,7,6,6
    db 7,9,6,6,6,7,8,8,8,8,9,10,9,10,9,9
    db 8,9,10,10,9,10,10,9,9,10,10,10,10,10,10,10
    db 9,10,10,11,10,10,10,10,10,10,10,11,10,11,10,10
    db 9,11,10,10,10,10,10,10,9,9,10,11,10,11,10,11
    db 10,12,10,11,10,12,11,12,10,12,10,11,10,11,11,11
    db 9,10,11,11,11,12,12,10,10,10,11,11,10,11,10,10
    db 9,11,10,11,10,11,11,11,10,11,11,12,11,11,10,10
    db 10,11,10,10,11,11,12,10,10,11,11,12,11,11,10,11
    db 9,12,10,11,11,11,10,11,10,11,10,11,9,10,9,7
    db 3,5,6,6,7,7,8,8,8,9,9,9,11,10,10,10
    db 12,13,11,12,12,11,13,12,12,11,12,12,13,12,14,13
    db 14,13,15,13,14,15,15,14,13,15,15,14,15,14,15,15
    db 14,15,13,13,14,15,15,14,14,16,16,15,15,15,12,15
    db 10
sit13_second2:
    db 5,6,6,6,6,7,7,7,7,7,7,8,7,8,7,7
    db 7,8,8,8,8,9,8,9,8,9,9,9,7,9,8,8
    db 6,9,8,9,8,9,8,9,8,9,8,9,8,9,8,8
    db 8,8,8,9,8,9,8,9,9,10,8,10,8,9,9,8
    db 8,8,7,8,8,9,8,9,7,9,8,10,8,9,8,9
    db 8,9,8,8,8,9,9,9,9,10,9,11,9,10,9,10
    db 8,8,8,9,8,8,8,9,9,8,9,10,8,9,8,8
    db 8,11,8,7,8,9,9,9,9,10,9,10,9,10,9,8
    db 8,9,9,10,9,10,9,10,8,10,9,10,9,11,10,11
    db 9,11,10,10,10,11,9,11,9,10,9,11,9,11,10,10
    db 9,10,9,9,8,10,9,11,9,9,9,11,10,11,9,11
    db 9,11,9,11,10,11,10,11,10,11,9,10,10,11,10,10
    db 8,10,9,10,10,11,9,11,9,10,10,11,9,10,10,9
    db 9,10,9,10,9,10,9,10,9,11,9,11,10,10,9,10
    db 9,11,9,11,9,11,9,10,9,11,9,11,9,11,9,10
    db 8,11,9,10,9,10,9,10,8,10,8,9,8,9,8,7
    db 4,4,5,6,6,6,7,7,7,7,8,8,8,7,8,8
    db 9,9,10,10,10,10,10,10,11,11,10,10,12,11,11,12
    db 12,11,12,12,11,12,12,12,12,12,12,11,12,11,13,12
    db 13,12,13,14,14,14,15,13,14,13,14,18,18,17,7,16
    db 9
sit13_off2:
    db 5,6,4,4,3,3,3,3,3,4,4,4,6
sit13_first3:
    db 6,6,6,6,6,9,8,8,4,9,8,9,8,9,9,9
    db 8,9,9,10,8,10,10,10,9,10,10,10,9,10,10,9
    db 9,9,8,10,9,10,9,10,9,10,9,10,9,9,8,9
    db 8,9,9,9,10,10,10,10,9,9,9,10,9,10,9,9
    db 7,8,8,9,8,9,9,9,8,9,9,10,9,9,8,9
    db 8,9,8,8,8,9,9,9,9,9,10,10,10,10,10,9
    db 8,8,9,8,9,7,8,8,9,8,10,10,8,9,8,8
    db 8,10,8,8,8,8,9,9,9,9,10,10,10,10,10,9
    db 7,9,9,10,10,10,10,10,9,10,10,10,10,10,10,9
    db 9,10,10,10,10,10,10,10,10,9,10,10,10,10,10,10
    db 9,10,10,10,10,10,10,10,9,9,9,10,10,10,10,10
    db 10,10,10,10,10,10,10,10,10,10,9,10,10,10,10,9
    db 8,9,10,10,10,10,10,10,10,10,10,10,9,10,10,10
    db 9,10,10,10,10,10,10,10,10,10,10,10,10,10,10,9
    db 9,10,10,10,10,10,10,9,10,10,10,10,10,10,9,9
    db 9,10,10,10,10,10,10,9,9,10,9,9,8,9,8,9
    db 4,6,6,6,7,8,8,9,9,10,10,10,9,10,10,10
    db 10,10,10,10,10,10,10,10,10,10,10,10,10,10,7,10
    db 10,10,7,10,10,7,7,7,7,7,6,7,10,7,7,10
    db 7,7,7,6,7,6,6,7,7,6,6,9,6,9,10,6
    db 10
sit13_second3:
    db 5,6,6,6,6,7,7,7,6,8,7,8,7,9,8,8
    db 7,7,8,9,9,9,9,10,8,9,9,10,8,10,9,8
    db 6,10,8,10,8,10,9,9,9,9,9,10,9,9,8,9
    db 8,9,8,9,9,10,9,10,9,9,8,10,9,11,10,8
    db 8,8,8,9,7,9,9,10,8,9,8,11,9,10,9,10
    db 8,9,9,9,9,8,9,9,10,10,10,12,10,11,10,10
    db 8,9,9,9,8,9,8,8,10,9,10,11,8,10,9,9
    db 8,12,8,9,9,9,9,8,9,10,9,12,10,10,10,8
    db 7,11,10,9,10,11,9,11,7,11,10,12,10,12,10,11
    db 9,11,9,12,10,12,10,12,10,9,11,12,10,12,10,11
    db 9,10,9,10,9,11,11,12,9,10,8,12,11,12,9,12
    db 10,12,10,13,10,12,10,12,10,12,10,9,10,12,10,9
    db 8,11,10,12,10,12,10,12,10,11,10,12,8,12,10,11
    db 10,10,10,12,9,11,10,12,10,12,11,12,10,9,10,12
    db 9,10,10,12,10,11,10,11,10,12,8,12,9,12,8,12
    db 8,11,10,11,10,11,9,10,8,10,9,9,8,9,8,7
    db 4,3,5,5,6,5,6,6,7,7,8,8,8,7,7,7
    db 9,8,9,9,11,9,11,9,8,9,9,11,12,11,12,12
    db 13,13,12,13,14,13,14,13,14,13,13,13,12,13,13,12
    db 13,13,14,14,13,13,14,14,14,14,15,18,17,18,8,16
    db 10
sit13_off3:
    db 6,7,4,4,3,3,3,3,3,4,4,4,5,7
sit13_first4:
    db 2,6,6,7,7,8,7,8,7,8,8,9,8,9,9,9
    db 8,8,9,9,9,10,10,9,8,10,9,10,9,10,9,9
    db 6,9,8,9,9,10,9,9,9,10,9,9,9,9,8,8
    db 8,8,8,9,9,9,9,9,9,9,9,9,9,10,10,9
    db 7,7,8,8,8,8,9,9,7,8,9,10,8,8,7,8
    db 8,10,8,8,8,9,8,9,9,10,9,11,10,11,9,9
    db 8,7,9,8,8,6,8,8,8,7,10,9,7,8,7,7
    db 8,10,7,7,7,8,9,9,9,9,10,11,9,11,10,9
    db 7,9,10,10,10,11,11,10,10,11,10,10,10,11,11,10
    db 9,10,10,11,10,11,10,11,10,10,10,11,10,11,10,10
    db 9,10,10,11,10,10,10,10,9,10,10,10,10,11,10,11
    db 10,11,10,11,11,11,10,12,10,11,10,11,10,11,11,10
    db 8,10,10,11,10,11,11,11,10,11,10,11,10,11,11,11
    db 9,10,11,11,10,11,11,11,10,11,11,11,10,10,10,10
    db 10,11,10,10,11,11,10,10,9,11,10,10,11,11,10,10
    db 10,11,10,10,10,10,10,10,9,11,10,10,8,10,8,6
    db 5,6,6,7,7,8,8,8,9,10,11,10,10,11,11,12
    db 12,10,11,12,12,12,12,13,13,13,13,13,12,13,13,15
    db 14,12,14,15,16,12,12,13,15,14,16,15,17,18,15,17
    db 16,15,15,15,15,13,13,10,14,12,13,17,17,18,10,17
    db 4
sit13_second4:
    db 4,5,6,6,6,6,7,7,6,7,7,9,6,8,8,7
    db 7,8,8,8,6,9,8,8,7,9,8,9,8,9,8,9
    db 6,9,8,9,8,10,9,9,8,10,8,10,8,9,8,9
    db 8,8,7,9,9,9,9,9,8,10,9,10,9,10,9,8
    db 7,8,9,9,8,9,9,9,7,10,9,10,9,9,8,9
    db 8,9,8,8,8,9,9,10,9,9,8,11,9,11,10,10
    db 8,8,10,8,8,9,9,9,10,9,10,11,9,9,9,9
    db 8,9,8,8,8,10,10,9,9,8,10,11,10,11,11,9
    db 8,9,10,11,9,10,11,11,9,12,10,10,10,12,11,11
    db 9,11,11,12,9,11,9,10,10,10,10,12,9,11,10,11
    db 9,11,11,11,10,11,11,12,9,10,10,12,11,11,10,11
    db 9,11,10,11,10,11,9,11,11,9,8,11,10,11,11,10
    db 7,12,11,11,11,11,11,12,10,12,11,13,11,10,12,11
    db 10,11,10,11,10,11,11,11,10,12,11,11,10,11,10,10
    db 10,11,10,12,11,12,10,11,9,11,10,11,10,11,10,12
    db 9,11,11,11,9,11,10,10,9,11,10,10,9,10,9,7
    db 4,5,5,5,6,6,7,6,8,7,8,9,9,7,8,8
    db 10,9,10,10,12,10,11,11,11,11,10,11,12,11,11,11
    db 11,11,13,12,11,12,13,12,12,12,13,11,9,12,13,7
    db 13,11,13,11,10,11,13,15,15,12,14,15,15,15,6,15
    db 5
sit13_off4:
    db 3,6,5,4,2,3,3,3,4,4,6
sit13_first5:
    db 7,9,9,9,9,9,9,9,9,8,9,9,9,7,9,9
    db 9,9,9,9,9,9,9,10,9,10,9,10,9,10,9,9
    db 5,9,7,9,9,9,9,9,7,7,7,9,7,7,8,7
    db 8,8,7,7,9,9,9,9,7,7,7,9,9,9,9,9
    db 9,7,9,7,7,7,7,9,9,7,9,9,7,7,7,7
    db 7,9,7,8,7,9,9,9,9,9,9,9,9,9,9,9
    db 9,7,8,7,7,7,8,8,6,7,9,7,7,8,7,5
    db 6,9,5,7,5,6,7,7,9,8,9,9,9,9,9,9
    db 9,9,10,9,10,10,10,9,9,10,10,10,10,10,10,10
    db 9,10,10,10,10,10,10,10,10,10,10,10,9,10,10,10
    db 9,10,10,10,9,9,10,9,9,9,9,10,10,10,10,10
    db 10,10,10,10,10,10,9,10,10,10,10,10,10,10,10,10
    db 9,10,10,10,9,10,10,10,9,9,9,10,10,10,10,10
    db 9,10,9,10,10,9,10,10,9,10,10,10,10,10,10,10
    db 9,10,10,10,10,10,10,10,10,10,10,10,10,10,10,10
    db 9,10,10,10,10,10,10,10,9,10,9,10,9,10,10,9
    db 5,6,8,8,7,7,7,9,9,9,9,9,9,9,9,9
    db 9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9
    db 9,10,10,10,10,10,10,10,10,10,10,10,10,10,10,10
    db 10,10,10,10,10,10,10,10,9,10,10,5,10,8,9,8
    db 9
sit13_second5:
    db 8,10,11,11,11,12,11,11,12,6,11,12,10,5,12,12
    db 12,12,12,12,12,13,13,14,13,13,12,13,12,13,12,15
    db 4,10,7,9,11,11,10,9,6,7,8,9,6,7,6,7
    db 8,7,7,8,8,8,8,8,8,9,8,7,10,9,10,10
    db 11,7,8,6,7,8,8,9,8,7,10,10,8,7,8,8
    db 7,10,7,6,7,9,9,8,11,11,11,10,11,11,11,8
    db 11,6,7,6,6,6,6,8,7,6,10,9,6,7,6,6
    db 7,10,6,5,6,7,7,7,10,8,11,9,13,7,14,16
    db 12,14,14,15,15,16,16,14,15,15,15,15,15,15,15,15
    db 14,15,13,14,14,16,15,17,14,17,15,17,12,14,13,16
    db 12,17,13,17,14,13,13,14,14,12,13,15,15,14,15,17
    db 14,17,15,14,15,16,12,16,15,14,15,16,15,16,17,17
    db 15,15,17,17,13,14,15,15,13,12,16,16,17,14,15,16
    db 15,15,13,13,15,13,16,17,15,17,17,17,16,17,14,17
    db 14,16,15,17,15,15,14,17,15,17,15,16,15,15,16,16
    db 14,17,17,15,15,16,15,17,15,14,16,16,16,16,16,12
    db 4,4,5,5,6,6,6,7,7,7,8,8,8,8,9,9
    db 9,9,9,10,10,10,11,10,11,11,11,11,11,12,12,12
    db 13,13,12,13,12,14,14,12,13,13,13,13,14,12,13,13
    db 14,14,14,13,14,14,15,15,13,15,13,17,17,17,9,17
    db 7
sit13_off5:
    db 6,7,7,6,4,3,2,2,3,3,6
sit13_sets:                     ; first, second, offset table, offset size
    dd sit13_first1, sit13_second1, sit13_off1, 11
    dd sit13_first2, sit13_second2, sit13_off2, 13
    dd sit13_first3, sit13_second3, sit13_off3, 14
    dd sit13_first4, sit13_second4, sit13_off4, 11
    dd sit13_first5, sit13_second5, sit13_off5, 11
sit13_meta:
    dw 1496,88,64,192,0,120,43,20
    dw 12,28,27,11,16,32,56,24
    dw 216,3032,384,1664,896,3968,1920,1152
    dw 128,640,984,4056,2008,2520,472,4
    dw 1,2,7,3,8
sit13_metalen:
    db 11,8,8,8,8,7,6,5,5,5,5,6,5,6,7,7
    db 9,12,10,11,11,12,12,11,11,11,12,12,12,12,12,5
    db 2,2,3,4,5
; StuffIt method 15 (Arsenic): block randomisation table
ars_rand:
    dw 238,86,248,195,157,159,174,44,173,205,36,157,166,257,24,185
    dw 161,130,117,233,159,85,102,106,134,113,220,132,86,150,86,161
    dw 132,120,183,50,106,3,227,2,17,257,8,68,131,256,67,227
    dw 28,240,134,106,107,15,3,45,134,23,123,16,246,128,120,122
    dw 161,225,239,140,246,135,75,167,226,119,250,184,129,238,119,192
    dw 157,41,32,39,113,18,224,107,209,124,10,137,125,135,196,257
    dw 193,49,175,56,3,104,27,118,121,63,219,199,27,54,123,226
    dw 99,129,238,12,99,139,120,56,151,155,215,143,221,242,163,119
    dw 140,195,57,32,179,18,17,14,23,66,128,44,196,146,89,200
    dw 219,64,118,100,180,85,26,158,254,95,6,60,65,239,212,170
    dw 152,41,205,31,2,168,135,210,160,147,152,239,12,67,237,157
    dw 194,235,129,233,100,35,104,30,37,87,222,154,207,127,229,186
    dw 65,234,234,54,26,40,121,32,94,24,78,124,142,88,122,239
    dw 145,2,147,187,86,161,73,27,121,146,243,88,79,82,156,2
    dw 119,175,42,143,73,208,153,77,152,257,96,147,256,117,49,206
    dw 73,32,86,87,226,245,38,43,138,191,222,208,131,52,244,23
; ---- end of generated tables ----

; ---- desktop colours: AsmOS's own look, replaced by a scheme's ----
align 4
tc_first:
tc_text      dd C_TEXT
tc_brass     dd C_BRASS
tc_dim       dd C_DIM
tc_prog      dd C_PROG
tc_mark      dd C_GREEN
tc_panel     dd C_PANEL
tc_sel       dd C_SEL
tc_sel_off   dd C_SEL_OFF
tc_seltext   dd 0xFFFFFF
tc_sep       dd 0x4A423A
tc_track     dd 0x0A0806
tc_thumb     dd 0xB8893A
tc_thumbhi   dd 0xF2CC7A
tc_bigtime   dd C_GREEN
tc_bigshadow dd 0x0E2A0C
tc_last:
tc_defaults:
    dd C_TEXT, C_BRASS, C_DIM, C_PROG, C_GREEN, C_PANEL, C_SEL, C_SEL_OFF
    dd 0xFFFFFF, 0x4A423A, 0x0A0806, 0xB8893A, 0xF2CC7A, C_GREEN, 0x0E2A0C

; ---- Kaleidoscope schemes ----
align 8
ar_in        dq 0
ar_len       dq 0
ar_pos       dq 0
ar_out       dq 0
ar_outlen    dq 0
ar_done      dq 0
ar_block     dq 0
ar_trans     dq 0
ar_balloc    dq 0
ar_bsize     dq 0
ar_bbits     dq 0
ar_range     dq 0
ar_code      dq 0
ar_rand      dq 0
lz_in        dq 0
lz_len       dq 0
lz_pos       dq 0
ks_ws        dq 0
ks_pool      dq 0
ks_pool_used dq 0
ks_fork      dq 0
ks_flen      dq 0
ks_src       dq 0
ks_srclen    dq 0
ks_hqx       dq 0
ks_hqxlen    dq 0
ks_newfork   dq 0
ks_newlen    dq 0
ks_err       dq 0
ks_last_err  dq 0
ks_tmp_img   dq 0
ks_tmp_px    dq 0
ks_file      dq 0
ks_filelen   dq 0
ks_filecap   dq 0
ks_imgs:                        ; KS_NIMGS images of the current look
ks_win_a     dq 0
ks_win_i     dq 0
ks_close_a   dq 0
ks_close_i   dq 0
ks_stripes   dq 0
ks_desk      dq 0
ks_menu      dq 0
ks_menu_pat  dq 0
ks_menu_ovl  dq 0
ks_plac      dq 0
kf_title     dq 0
ks_nfound    dd 0
ks_want      dd 0
ks_want_cur  dd 0
ks_nfound_cur dd 0
ks_method    dd 0
ks_outlen    dd 0
ks_kind      dd 0
ks_menu_c    dd 0
ks_plac_c    dd 0
ks_desk_col  dd KS_DESK_DEFAULT
ks_menu_col  dd 0
ks_menu_text dd 0
ks_status_text dd 0
ks_band_a    dd 0
ks_band_i    dd 0
ks_fc        dd 0
ks_ct_t      dd 0               ; content rectangle in the window icon
ks_ct_l      dd 0
ks_ct_b      dd 0
ks_ct_r      dd 0
ks_tt_t      dd 0               ; title rectangle
ks_tt_l      dd 0
ks_tt_b      dd 0
ks_tt_r      dd 0
ks_has_title dd 0
ks_n_top     dd 0               ; pieces on the top, bottom, left sides
ks_n_bot     dd 0
ks_n_left    dd 0
ks_title_x   dd 0
ks_title_w   dd 0
ks_last_tile dd 0
ks_split_t   dd 0
ks_split_b   dd 0
ks_clip_x0   dd 0
ks_clip_x1   dd 0
kf_cx        dd 0
kf_cy        dd 0
kf_cw        dd 0
kf_ch        dd 0
kf_focus     dd 0
kf_tw        dd 0
kf_ox        dd 0
kf_oy        dd 0
kf_ow        dd 0
kf_oh        dd 0
kf_tx        dd 0
kf_ty        dd 0
kf_tmax      dd 0
ks_list_top  times KS_LIST_MAX * 2 dd 0
ks_list_bot  times KS_LIST_MAX * 2 dd 0
ks_list_left times KS_LIST_MAX * 2 dd 0
ks_have_src  db 0
ks_on        db 0               ; 1 = a scheme is in use
ks_name      times 64 db 0
ks_cur_name  times 64 db 0
ks_msg       times 128 db 0
ks_arg       times PATH_MAX db 0
ks_new_path  times PATH_MAX db 0
ks_cur_path  times PATH_MAX db 0
ar_mtf_models db 2,3,8, 4,7,4, 8,15,4, 16,31,4, 32,63,2, 64,127,2, 128,255,1
hqx_chars    db '!"#$%&', "'", '()*+,-012345689@ABCDEFGHIJKLMNPQRSTUVXYZ[`abcdefhijklmpqr'
%ifdef KS_TEST
kst_names    dq 0
kst_n        dd 0
kst_folder   times PATH_MAX db 0
kst_num      times 24 db 0
align 4
kst_crctab   times 256 dd 0
s_kst_tag    db 'KS', 9, 0
s_kst_err    db 'ERR', 9, 0
s_kst_done   db 'KS DONE', 10, 0
s_kst_fit    db 9, 'FIT', 9, 0
s_kst_builtin db 'KS', 9, 'built-in', 0
%endif

s_ks_hqx        db '(This file must be converted with BinHex', 0
s_ks_scheme     db 'Scheme: ', 0
s_ks_method     db 'Scheme is packed with a method AsmOS does not know', 0
s_ks_damaged    db 'Scheme archive is damaged', 0
s_ks_nomem      db 'Not enough memory for the scheme', 0
s_ks_notscheme  db 'No Kaleidoscope scheme in that file', 0
s_ks_notfound   db 'File not found', 0
s_ks_toobig     db 'File too big for a scheme', 0
s_ks_io         db 'Disk read error', 0
s_ks_loading    db 'Loading scheme...', 0
s_ks_off        db 'off', 0
s_ks_default    db 'default', 0
s_ks_from       db ' from ', 0
s_ks_seegui     db 'Type "gui" to see it on the desktop.', 10, 0
s_ks_builtin    db 'Look in use: AsmOS built-in (BoilerPlate)', 10, 0
s_ks_builtin_on db 'Look: AsmOS built-in (BoilerPlate)', 0
s_ks_usage      db 'theme FILE [N]  use the first (or Nth) Kaleidoscope scheme in FILE', 10
                db '                (.sit, .hqx, .bin, .rsrc, AppleDouble "._" files)', 10
                db 'theme off       back to the built-in look', 10, 0
s_ks_d_scheme   db 'Kaleidoscope scheme file - Enter applies it', 0
s_ks_d_current  db 'Scheme in use', 0
s_ks_d_current_n db 'In use - Enter again for its next scheme', 0
s_ks_d_builtin  db 'Enter goes back to AsmOS', "'", 's own look', 0
s_ks_d_builtin_on db 'In use: AsmOS', "'", 's own look', 0
s_ks_builtin_name db 'BoilerPlate (built-in)', 0
s_c_theme       db 'theme', 0
%ifdef KS_TEST
s_c_kstest      db 'kstest', 0
%endif

prog_descs:                     ; file name, description
    dd s_gp_cam, s_gd_cam
    dd s_gp_wifi, s_gd_wifi
    dd s_gp_hwinfo, s_gd_hwinfo
    dd s_gp_hello, s_gd_hello
    dd s_gp_primes, s_gd_primes
    dd s_gp_bounce, s_gd_bounce
    dd s_gp_crash, s_gd_crash
    dd 0
s_gp_cam     db 'cam.bin', 0
s_gd_cam     db 'USB webcam viewer with live filters', 0
s_gp_wifi    db 'wifi.bin', 0
s_gd_wifi    db 'AR9462 Wi-Fi scanner, join, DHCP, ping', 0
s_gp_hwinfo  db 'hwinfo.bin', 0
s_gd_hwinfo  db 'CPU, SMBIOS, PCI and ACPI details', 0
s_gp_hello   db 'hello.bin', 0
s_gd_hello   db 'Text and arguments example', 0
s_gp_primes  db 'primes.bin', 0
s_gd_primes  db 'Prime numbers (arithmetic example)', 0
s_gp_bounce  db 'bounce.bin', 0
s_gd_bounce  db 'Animation example, any key stops it', 0
s_gp_crash   db 'crash.bin', 0
s_gd_crash   db 'Divides by zero on purpose', 0
s_g_generic  db 'AsmOS program', 0

s_g_brand    db 'AsmOS', 0
s_ks_notfound_ui db 'No disk is mounted', 0
s_g_menu     db 'File Manager  -  Programs  -  Clock', 0
s_g_files    db 'File Manager', 0
s_g_viewer   db 'Viewer', 0
s_g_progs    db 'Programs', 0
s_g_clock    db 'Clock', 0
s_g_dial     db 'AsmOS', 0
s_g_days     db 'SunMonTueWedThuFriSat'
s_g_hints    db 'Tab panel  Enter open/run  A arguments  Bksp up  D disks  F5 refresh  Esc terminal', 0
s_g_vhints   db 'Up/Down PgUp/PgDn Home/End scroll   Esc close', 0
s_g_colon    db ': ', 0
s_g_up       db '..', 0
s_g_dir      db '<DIR>', 0
s_g_b        db ' B', 0
s_g_empty    db '(empty folder)', 0
s_g_nomount  db 'No FAT32 volume mounted.', 0
s_g_nomount2 db 'Press D to look for disks.', 0
s_g_noprogs  db 'No AsmOS programs found.', 0
s_g_noprogs2 db 'Put .bin files in /EFI/BOOT/programs', 0
s_g_running  db 'Running: ', 0
s_g_return   db 10, 'Press any key to return to the desktop.', 0
s_g_nomem    db 'Not enough memory for the desktop.', 10, 0
s_g_nomem_short db 'Not enough memory', 0
s_g_args_t   db 'Run with arguments', 0
s_g_prog     db 'Program: ', 0
s_g_args_hint db 'Enter runs it, Esc cancels', 0
s_g_notprog  db 'Pick a .bin program first', 0
s_g_toolong  db 'Path too long', 0
s_g_rescanned db 'Disks rescanned', 0
s_g_novol    db 'No FAT32 volume found', 0
s_g_readerr  db 'Could not read that file', 0
s_c_gui      db 'gui', 0
s_c_desk     db 'desktop', 0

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
