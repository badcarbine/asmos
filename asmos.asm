; =============================================================================
;  AsmOS - a tiny 32-bit x86 operating system written entirely in assembly
;
;  Layout of the disk image (one flat binary, assembled with NASM):
;    sector 0      : boot sector (loads the rest of the image with INT 13h)
;    sector 1..n   : stage 2 (16-bit real mode: memory map, font, video mode,
;                    A20, GDT, switch to protected mode) + 32-bit kernel
;
;  Drivers:
;    * Display: VESA VBE 2.0+ linear framebuffer driver (32/24/16 bpp)
;               with a VGA mode 13h (320x200x8, RGB332 palette) fallback.
;               Drawing goes through per-depth "convert" and "store" routines,
;               so everything above it (rectangles, font, console) is
;               depth independent.
;    * Keyboard: PS/2 controller, scancode set 1, shift + caps lock
;    * RTC:      CMOS real-time clock
;
;  Build:  nasm -f bin asmos.asm -o asmos.img
;  Run:    qemu-system-i386 -drive file=asmos.img,format=raw
;  Define FORCE_VGA (nasm -DFORCE_VGA ...) to test the mode 13h driver.
; =============================================================================

[bits 16]
[org 0x7C00]

VBE_INFO    equ 0x0600          ; 512-byte VbeInfoBlock
MODE_INFO   equ 0x0800          ; 256-byte ModeInfoBlock
E820_BUF    equ 0x0900          ; 24-byte memory map entry
FONT_ADDR   equ 0x1000          ; 4096-byte 8x16 font copied from the video BIOS
STACK_TOP   equ 0x90000

; -----------------------------------------------------------------------------
;  Stage 1: boot sector
; -----------------------------------------------------------------------------
boot:
    jmp short boot_code
    nop
    ; BIOS Parameter Block. Many real BIOSes only boot a USB stick (or treat
    ; it as a floppy) if this looks sane, and some patch it in memory, so no
    ; code lives here.
    db 'ASMOS1.0'               ; OEM name
    dw 512                      ; bytes per sector
    db 1                        ; sectors per cluster
    dw 1                        ; reserved sectors
    db 2                        ; FAT count
    dw 224                      ; root entries
    dw 2880                     ; total sectors
    db 0xF0                     ; media descriptor
    dw 9                        ; sectors per FAT
    dw 18                       ; sectors per track
    dw 2                        ; heads
    dd 0                        ; hidden sectors
    dd 0                        ; total sectors (32-bit)
    db 0x80, 0, 0x29            ; drive, reserved, extended boot signature
    dd 0x41534D31               ; volume serial
    db 'ASMOS      '            ; volume label
    db 'FAT12   '               ; file system type
    times 90 - ($ - $$) db 0

boot_code:
    jmp 0x0000:.start           ; normalise CS:IP to 0000:7Cxx
.start:
    cli
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov sp, 0x7C00
    sti
    cld
    mov [boot_drive], dl

    mov si, msg_boot
    call bios_print

    mov si, dap                 ; INT 13h extended read (LBA)
    mov ah, 0x42
    mov dl, [boot_drive]
    int 0x13
    jnc stage2

    ; Fallback for BIOSes without LBA (e.g. USB in floppy emulation):
    ; classic CHS read of sectors 2.. from track 0 (stage 2 is < 18 sectors).
    mov di, 3                   ; retries
.chs:
    xor ax, ax                  ; reset disk
    mov dl, [boot_drive]
    int 0x13
    mov ax, 0x0200
    mov al, [dap + 2]           ; sector count
    mov bx, stage2
    mov cx, 0x0002              ; cylinder 0, sector 2
    xor dh, dh                  ; head 0
    mov dl, [boot_drive]
    int 0x13
    jnc stage2
    dec di
    jnz .chs

.disk_err:
    mov si, msg_disk_err
    call bios_print
.hang:
    hlt
    jmp .hang

bios_print:                     ; DS:SI = zero-terminated string
    lodsb
    test al, al
    jz .done
    mov ah, 0x0E
    mov bx, 0x0007
    int 0x10
    jmp bios_print
.done:
    ret

dap:                            ; disk address packet
    db 0x10, 0
    dw (image_end - stage2 + 511) / 512   ; sectors to read
    dw stage2, 0                          ; destination 0000:7E00
    dq 1                                  ; starting LBA

boot_drive   db 0
msg_boot     db "AsmOS loading...", 13, 10, 0
msg_disk_err db "Disk read error", 0

    ; MBR partition table: one active partition covering the OS. Many BIOSes
    ; refuse to boot a USB stick in hard-disk mode without an active entry.
    times 446 - ($ - $$) db 0
    db 0x80                     ; active
    db 0, 2, 0                  ; CHS start: head 0, sector 2, cylinder 0
    db 0x7F                     ; type: reserved for experimental use
    db 1, 18, 0                 ; CHS end
    dd 1                        ; start LBA
    dd (image_end - stage2) / 512   ; sector count
    times 510 - ($ - $$) db 0
    dw 0xAA55

; -----------------------------------------------------------------------------
;  Stage 2: real-mode setup
; -----------------------------------------------------------------------------
stage2:
    ; --- memory map (E820), sum of usable RAM in KB ---
    xor ebx, ebx
.e820:
    mov eax, 0xE820
    mov edx, 0x534D4150
    mov ecx, 24
    mov di, E820_BUF
    mov dword [E820_BUF + 20], 1
    int 0x15
    jc .e820_done
    cmp eax, 0x534D4150
    jne .e820_done
    cmp dword [E820_BUF + 16], 1
    jne .e820_next
    mov eax, [E820_BUF + 8]
    mov edx, [E820_BUF + 12]
    shrd eax, edx, 10
    add [mem_kb], eax
.e820_next:
    test ebx, ebx
    jnz .e820
.e820_done:

    ; --- copy the 8x16 VGA font out of the video BIOS ---
    push ds
    mov ax, 0x1130
    mov bh, 6
    int 0x10                    ; ES:BP -> font
    push es
    pop ds
    mov si, bp
    xor ax, ax
    mov es, ax
    mov di, FONT_ADDR
    mov cx, 2048
    rep movsw
    pop ds

%ifdef FORCE_VGA
    jmp .vga_fallback
%endif

    ; --- VESA BIOS Extensions: find and set the best linear-framebuffer mode ---
    xor ax, ax
    mov es, ax
    mov di, VBE_INFO
    mov dword [VBE_INFO], 'VBE2'
    mov ax, 0x4F00
    int 0x10
    cmp ax, 0x004F
    jne .vga_fallback
    cmp dword [VBE_INFO], 'VESA'
    jne .vga_fallback
    cmp byte [VBE_INFO + 5], 2  ; need VBE 2.0+ for linear framebuffers
    jb .vga_fallback

    mov bx, mode_prefs
.try_pref:
    mov ax, [bx]
    test ax, ax
    jz .vga_fallback
    mov [want_w], ax
    mov ax, [bx + 2]
    mov [want_h], ax
    mov al, [bx + 4]
    mov [want_bpp], al
    push bx
    call vbe_find_mode
    pop bx
    jc .next_pref
    push bx
    push cx
    mov bx, cx
    or bx, 0x4000               ; use linear framebuffer
    mov ax, 0x4F02
    int 0x10
    pop cx
    pop bx
    cmp ax, 0x004F
    je .vbe_ok
.next_pref:
    add bx, 6
    jmp .try_pref

.vbe_ok:
    mov [vbe_mode], cx
    mov eax, [MODE_INFO + 40]
    mov [fb_addr], eax
    movzx eax, word [MODE_INFO + 16]
    mov [fb_pitch], eax
    movzx eax, word [MODE_INFO + 18]
    mov [fb_w], eax
    movzx eax, word [MODE_INFO + 20]
    mov [fb_h], eax
    movzx eax, byte [MODE_INFO + 25]
    mov [fb_bpp], eax
    mov byte [drv_type], 1
    jmp .video_done

.vga_fallback:
    mov ax, 0x0013              ; VGA 320x200, 256 colours
    int 0x10
    mov dword [fb_addr], 0xA0000
    mov dword [fb_pitch], 320
    mov dword [fb_w], 320
    mov dword [fb_h], 200
    mov dword [fb_bpp], 8
    mov byte [drv_type], 0
.video_done:

    ; --- A20 line ---
    mov ax, 0x2401
    int 0x15
    in al, 0x92
    or al, 2
    and al, 0xFE
    out 0x92, al

    ; --- enter 32-bit protected mode ---
    cli
    mov al, 0xFF                ; mask all PIC interrupts (drivers poll)
    out 0x21, al
    out 0xA1, al
    lgdt [gdt_desc]
    mov eax, cr0
    or eax, 1
    mov cr0, eax
    jmp 0x08:pm_entry

; Search the VBE mode list for want_w x want_h x want_bpp with a linear
; framebuffer in direct-colour memory model. Returns CF=0, CX=mode on success.
vbe_find_mode:
    mov si, [VBE_INFO + 14]
    mov ax, [VBE_INFO + 16]
    mov fs, ax
.loop:
    mov cx, [fs:si]
    cmp cx, 0xFFFF
    je .not_found
    add si, 2
    push si
    push cx
    push fs
    xor ax, ax
    mov es, ax
    mov di, MODE_INFO
    mov ax, 0x4F01
    int 0x10
    pop fs
    pop cx
    pop si
    cmp ax, 0x004F
    jne .loop
    mov ax, [MODE_INFO]
    and ax, 0x91                ; supported + graphics + linear FB
    cmp ax, 0x91
    jne .loop
    mov ax, [MODE_INFO + 18]
    cmp ax, [want_w]
    jne .loop
    mov ax, [MODE_INFO + 20]
    cmp ax, [want_h]
    jne .loop
    mov al, [MODE_INFO + 25]
    cmp al, [want_bpp]
    jne .loop
    cmp byte [MODE_INFO + 27], 6 ; direct colour
    jne .loop
    clc
    ret
.not_found:
    stc
    ret

mode_prefs:                     ; width, height, bpp, pad
    dw 1024, 768
    db 32, 0
    dw 800, 600
    db 32, 0
    dw 1024, 768
    db 24, 0
    dw 800, 600
    db 24, 0
    dw 1024, 768
    db 16, 0
    dw 800, 600
    db 16, 0
    dw 640, 480
    db 32, 0
    dw 640, 480
    db 16, 0
    dw 0

want_w   dw 0
want_h   dw 0
want_bpp db 0

align 8
gdt:
    dq 0
    dq 0x00CF9A000000FFFF       ; 0x08: code, base 0, limit 4 GB
    dq 0x00CF92000000FFFF       ; 0x10: data, base 0, limit 4 GB
gdt_desc:
    dw gdt_desc - gdt - 1
    dd gdt

; =============================================================================
;  32-bit protected-mode kernel
; =============================================================================
[bits 32]

pm_entry:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    mov esp, STACK_TOP
    cld

    call gfx_init
    call draw_desktop
    call con_clear
    call print_banner
    jmp shell

; -----------------------------------------------------------------------------
;  Display driver
; -----------------------------------------------------------------------------
; Driver state (filled in by stage 2)
fb_addr   dd 0
fb_pitch  dd 0
fb_w      dd 0
fb_h      dd 0
fb_bpp    dd 0
fb_Bpp    dd 0
drv_type  db 0                  ; 0 = VGA mode 13h, 1 = VBE LFB
vbe_mode  dw 0
mem_kb    dd 0
drv_conv  dd conv32             ; 0xRRGGBB -> native pixel value (in/out EAX)
drv_store dd store32            ; store EAX at [EDI], advance EDI

gfx_init:
    pushad
    mov eax, [fb_bpp]
    cmp eax, 32
    je .b32
    cmp eax, 24
    je .b24
    cmp eax, 16
    je .b16
    mov dword [fb_Bpp], 1
    mov dword [drv_conv], conv8
    mov dword [drv_store], store8
    call set_palette_rgb332
    jmp .status
.b32:
    mov dword [fb_Bpp], 4
    mov dword [drv_conv], conv32
    mov dword [drv_store], store32
    jmp .status
.b24:
    mov dword [fb_Bpp], 3
    mov dword [drv_conv], conv32
    mov dword [drv_store], store24
    jmp .status
.b16:
    mov dword [fb_Bpp], 2
    mov dword [drv_conv], conv16
    mov dword [drv_store], store16
.status:                        ; build "1024x768x32 VBE" for the top bar
    mov edi, status_str
    mov eax, [fb_w]
    call itoa_dec
    mov al, 'x'
    stosb
    mov eax, [fb_h]
    call itoa_dec
    mov al, 'x'
    stosb
    mov eax, [fb_bpp]
    call itoa_dec
    mov esi, s_vbe_tag
    cmp byte [drv_type], 1
    je .cp
    mov esi, s_vga_tag
.cp:
    lodsb
    stosb
    test al, al
    jnz .cp
    popad
    ret

conv32:
    and eax, 0x00FFFFFF
    ret

conv16:                         ; RGB565
    push ebx
    push ecx
    mov ebx, eax
    shr ebx, 8
    and ebx, 0xF800
    mov ecx, eax
    shr ecx, 5
    and ecx, 0x07E0
    shr eax, 3
    and eax, 0x001F
    or eax, ebx
    or eax, ecx
    pop ecx
    pop ebx
    ret

conv8:                          ; RGB332 palette index
    push ebx
    push ecx
    mov ebx, eax
    shr ebx, 16
    and ebx, 0xE0
    mov ecx, eax
    shr ecx, 11
    and ecx, 0x1C
    shr eax, 6
    and eax, 0x03
    or eax, ebx
    or eax, ecx
    pop ecx
    pop ebx
    ret

store32:
    mov [edi], eax
    add edi, 4
    ret
store24:
    mov [edi], ax
    ror eax, 16
    mov [edi + 2], al
    rol eax, 16
    add edi, 3
    ret
store16:
    mov [edi], ax
    add edi, 2
    ret
store8:
    mov [edi], al
    inc edi
    ret

; Program the VGA DAC with a 3-3-2 RGB palette so 8-bit modes can show
; approximate true colour.
set_palette_rgb332:
    pushad
    mov dx, 0x3C8
    xor al, al
    out dx, al
    inc dx
    xor ecx, ecx
.l:
    mov eax, ecx
    shr eax, 5
    and eax, 7
    mov al, [pal3 + eax]
    out dx, al
    mov eax, ecx
    shr eax, 2
    and eax, 7
    mov al, [pal3 + eax]
    out dx, al
    mov eax, ecx
    and eax, 3
    mov al, [pal2 + eax]
    out dx, al
    inc ecx
    cmp ecx, 256
    jb .l
    popad
    ret
pal3 db 0, 9, 18, 27, 36, 45, 54, 63
pal2 db 0, 21, 42, 63

; EAX = x, EBX = y  ->  EDI = framebuffer address
pixel_addr:
    push edx
    mov edi, ebx
    imul edi, [fb_pitch]
    mov edx, eax
    imul edx, [fb_Bpp]
    add edi, edx
    add edi, [fb_addr]
    pop edx
    ret

; EAX = x, EBX = y, ECX = w, EDX = h, ESI = 0xRRGGBB  (clipped to screen)
fill_rect:
    pushad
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
    call pixel_addr
    mov eax, esi
    call [drv_conv]
    mov esi, eax
.row:
    push edi
    push ecx
    mov eax, esi
    cmp dword [fb_Bpp], 4
    jne .slow
    rep stosd                   ; fast path for 32 bpp
    jmp .row_done
.slow:
    call [drv_store]
    dec ecx
    jnz .slow
.row_done:
    pop ecx
    pop edi
    add edi, [fb_pitch]
    dec edx
    jnz .row
.done:
    popad
    ret

; EAX = x, EBX = y, CL = character, ESI = fg, EBP = bg (-1 = transparent)
draw_char:
    pushad
    mov edx, eax
    add edx, 8
    cmp edx, [fb_w]
    ja .done
    mov edx, ebx
    add edx, 16
    cmp edx, [fb_h]
    ja .done
    movzx ecx, cl
    shl ecx, 4
    add ecx, FONT_ADDR
    mov [dc_glyph], ecx
    push eax
    mov eax, esi
    call [drv_conv]
    mov [dc_fg], eax
    mov eax, ebp
    cmp eax, -1
    je .bg_set
    call [drv_conv]
.bg_set:
    mov [dc_bg], eax
    pop eax
    call pixel_addr
    mov esi, [dc_glyph]
    mov edx, 16
.row:
    push edi
    mov bl, [esi]
    inc esi
    mov ecx, 8
.bit:
    shl bl, 1
    jnc .bg
    mov eax, [dc_fg]
    call [drv_store]
    jmp .next
.bg:
    cmp dword [dc_bg], -1
    je .skip
    mov eax, [dc_bg]
    call [drv_store]
    jmp .next
.skip:
    add edi, [fb_Bpp]
.next:
    dec ecx
    jnz .bit
    pop edi
    add edi, [fb_pitch]
    dec edx
    jnz .row
.done:
    popad
    ret
dc_glyph dd 0
dc_fg    dd 0
dc_bg    dd 0

; EAX = x, EBX = y, EDX = string, ESI = fg, EBP = bg
draw_string:
    pushad
.l:
    mov cl, [edx]
    test cl, cl
    jz .done
    call draw_char
    add eax, 8
    inc edx
    jmp .l
.done:
    popad
    ret

; -----------------------------------------------------------------------------
;  Desktop
; -----------------------------------------------------------------------------
win_x dd 0
win_y dd 0
win_w dd 0
win_h dd 0

draw_desktop:
    pushad
    ; vertical gradient background 0x0F2027 -> 0x2C5364
    xor ebx, ebx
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

    ; top bar
    xor eax, eax
    xor ebx, ebx
    mov ecx, [fb_w]
    mov edx, 22
    mov esi, 0x161A1E
    call fill_rect
    mov eax, 8
    mov ebx, 3
    mov edx, s_brand
    mov esi, 0x7FDBFF
    mov ebp, -1
    call draw_string
    mov edx, status_str         ; right-aligned video mode
    xor ecx, ecx
.len:
    cmp byte [edx + ecx], 0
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

    ; window geometry: margin = width / 32
    mov eax, [fb_w]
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

    ; shadow, border, body, title bar
    mov eax, [win_x]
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
    mov edx, s_title
    mov esi, 0xFFFFFF
    mov ebp, -1
    call draw_string

    ; three title-bar buttons
    mov eax, [win_x]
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

    ; console area inside the window
    mov eax, [win_x]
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
    popad
    ret

; -----------------------------------------------------------------------------
;  Text console (rendered with the display driver)
; -----------------------------------------------------------------------------
con_x    dd 0
con_y    dd 0
con_cols dd 0
con_rows dd 0
cur_col  dd 0
cur_row  dd 0
con_fg   dd 0xD8DEE9
con_bg   dd 0x101418

; CL = character, drawn at the cursor cell
con_draw_cell:
    push eax
    push ebx
    push esi
    push ebp
    mov eax, [cur_col]
    shl eax, 3
    add eax, [con_x]
    mov ebx, [cur_row]
    shl ebx, 4
    add ebx, [con_y]
    mov esi, [con_fg]
    mov ebp, [con_bg]
    call draw_char
    pop ebp
    pop esi
    pop ebx
    pop eax
    ret

con_clear:
    pushad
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
    popad
    ret

con_scroll:
    pushad
    mov eax, [con_x]
    mov ebx, [con_y]
    call pixel_addr             ; EDI = first pixel row of the console
    mov esi, [fb_pitch]
    shl esi, 4
    add esi, edi                ; ESI = 16 pixel rows further down
    mov ebx, [con_cols]
    shl ebx, 3
    imul ebx, [fb_Bpp]          ; bytes per console pixel row
    mov edx, [con_rows]
    dec edx
    shl edx, 4                  ; pixel rows to move
    jz .clear
.mv:
    push esi
    push edi
    mov ecx, ebx
    rep movsb
    pop edi
    pop esi
    add esi, [fb_pitch]
    add edi, [fb_pitch]
    dec edx
    jnz .mv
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
    popad
    ret

; AL = character
con_putc:
    pushad
    mov dl, al
    mov cl, ' '                 ; erase cursor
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
    popad
    ret

; ESI = zero-terminated string
con_puts:
    pushad
.l:
    lodsb
    test al, al
    jz .done
    call con_putc
    jmp .l
.done:
    popad
    ret

; ESI = string, EAX = colour
con_puts_color:
    push dword [con_fg]
    mov [con_fg], eax
    call con_puts
    pop dword [con_fg]
    ret

; EAX = value, EDI = buffer -> decimal digits written, EDI advanced
itoa_dec:
    push eax
    push ebx
    push ecx
    push edx
    mov ebx, 10
    xor ecx, ecx
.div:
    xor edx, edx
    div ebx
    push edx
    inc ecx
    test eax, eax
    jnz .div
.out:
    pop eax
    add al, '0'
    stosb
    loop .out
    mov byte [edi], 0
    pop edx
    pop ecx
    pop ebx
    pop eax
    ret

con_print_dec:
    pushad
    mov edi, num_buf
    call itoa_dec
    mov esi, num_buf
    call con_puts
    popad
    ret

con_print_hex:
    pushad
    mov edx, eax
    mov al, '0'
    call con_putc
    mov al, 'x'
    call con_putc
    mov ecx, 8
.l:
    rol edx, 4
    mov eax, edx
    and eax, 15
    mov al, [hex_digits + eax]
    call con_putc
    loop .l
    popad
    ret

; EAX = 0..99, printed with two digits
con_print_2d:
    pushad
    xor edx, edx
    mov ebx, 10
    div ebx
    add al, '0'
    call con_putc
    mov al, dl
    add al, '0'
    call con_putc
    popad
    ret

; -----------------------------------------------------------------------------
;  PS/2 keyboard driver (polled, scancode set 1)
; -----------------------------------------------------------------------------
kbd_shift db 0
kbd_caps  db 0

; Returns AL = ASCII character (blocks until a printable key / Enter / BS)
kbd_getchar:
    push ebx
.wait:
    in al, 0x64
    test al, 1
    jz .wait
    test al, 0x20               ; data from the mouse port: discard
    jnz .discard
    in al, 0x60
    cmp al, 0x2A
    je .shift_on
    cmp al, 0x36
    je .shift_on
    cmp al, 0xAA
    je .shift_off
    cmp al, 0xB6
    je .shift_off
    cmp al, 0x3A
    je .caps
    test al, 0x80               ; key release / E0 prefix
    jnz .wait
    movzx ebx, al
    cmp ebx, 0x3A
    jae .wait
    cmp byte [kbd_shift], 0
    jne .shifted
    mov al, [keymap + ebx]
    jmp .got
.shifted:
    mov al, [keymap_shift + ebx]
.got:
    test al, al
    jz .wait
    cmp byte [kbd_caps], 0
    je .ret
    mov bl, al                  ; caps lock flips letter case
    or bl, 0x20
    cmp bl, 'a'
    jb .ret
    cmp bl, 'z'
    ja .ret
    xor al, 0x20
.ret:
    pop ebx
    ret
.discard:
    in al, 0x60
    jmp .wait
.shift_on:
    mov byte [kbd_shift], 1
    jmp .wait
.shift_off:
    mov byte [kbd_shift], 0
    jmp .wait
.caps:
    xor byte [kbd_caps], 1
    jmp .wait

keymap:
    db 0, 27, '1234567890-=', 8, 9
    db 'qwertyuiop[]', 10, 0
    db "asdfghjkl;'`", 0, '\'
    db 'zxcvbnm,./', 0, '*', 0, ' '
keymap_shift:
    db 0, 27, '!@#$%^&*()_+', 8, 9
    db 'QWERTYUIOP{}', 10, 0
    db 'ASDFGHJKL:"~', 0, '|'
    db 'ZXCVBNM<>?', 0, '*', 0, ' '

; -----------------------------------------------------------------------------
;  CMOS real-time clock driver
; -----------------------------------------------------------------------------
; AL = register -> AL = value (converted from BCD when needed)
rtc_read:
    push edx
    mov dl, al
.busy:
    mov al, 0x0A
    out 0x70, al
    in al, 0x71
    test al, 0x80               ; update in progress
    jnz .busy
    mov al, dl
    out 0x70, al
    in al, 0x71
    mov dl, al
    mov al, 0x0B
    out 0x70, al
    in al, 0x71
    test al, 4                  ; binary mode?
    mov al, dl
    jnz .done
    mov dh, al                  ; BCD -> binary
    shr al, 4
    mov dl, 10
    mul dl
    and dh, 0x0F
    add al, dh
.done:
    movzx eax, al
    pop edx
    ret

; -----------------------------------------------------------------------------
;  Shell
; -----------------------------------------------------------------------------
LINE_MAX equ 72

print_banner:
    mov esi, s_banner1
    mov eax, 0x7FDBFF
    call con_puts_color
    mov esi, s_banner2
    call con_puts
    ret

shell:
.prompt:
    mov esi, s_prompt
    mov eax, 0x50FA7B
    call con_puts_color
    xor ecx, ecx                ; line length
.key:
    call kbd_getchar
    cmp al, 10
    je .enter
    cmp al, 8
    je .bs
    cmp al, 32
    jb .key
    cmp ecx, LINE_MAX
    jae .key
    mov [line_buf + ecx], al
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
    mov byte [line_buf + ecx], 0
    mov al, 10
    call con_putc
    call run_command
    jmp .prompt

run_command:
    mov esi, line_buf
.skip:
    cmp byte [esi], ' '
    jne .skipped
    inc esi
    jmp .skip
.skipped:
    cmp byte [esi], 0
    je .ret
    mov ebx, cmd_table
.next:
    mov edi, [ebx]
    test edi, edi
    jz .unknown
    push esi
.cmp:
    mov al, [edi]
    test al, al
    jz .name_end
    cmp al, [esi]
    jne .mismatch
    inc esi
    inc edi
    jmp .cmp
.name_end:
    mov al, [esi]
    test al, al
    jz .match
    cmp al, ' '
    je .match
.mismatch:
    pop esi
    add ebx, 8
    jmp .next
.match:
    pop eax                     ; discard saved start; ESI -> arguments
.args:
    cmp byte [esi], ' '
    jne .call
    inc esi
    jmp .args
.call:
    call [ebx + 4]
.ret:
    ret
.unknown:
    push esi
    mov esi, s_unknown
    mov eax, 0xFF6B6B
    call con_puts_color
    pop esi
    call con_puts
    mov al, 10
    call con_putc
    ret

cmd_table:
    dd s_c_help,   cmd_help
    dd s_c_clear,  cmd_clear
    dd s_c_cls,    cmd_clear
    dd s_c_info,   cmd_info
    dd s_c_time,   cmd_time
    dd s_c_echo,   cmd_echo
    dd s_c_mandel, cmd_mandel
    dd s_c_demo,   cmd_demo
    dd s_c_about,  cmd_about
    dd s_c_reboot, cmd_reboot
    dd s_c_halt,   cmd_halt
    dd 0

cmd_help:
    mov esi, s_help
    jmp con_puts

cmd_clear:
    jmp con_clear

cmd_echo:
    call con_puts
    mov al, 10
    jmp con_putc

cmd_about:
    mov esi, s_about
    jmp con_puts

cmd_info:
    mov esi, s_i_driver
    call con_puts
    mov esi, s_drv_vga
    cmp byte [drv_type], 1
    jne .drv
    mov esi, s_drv_vbe
.drv:
    call con_puts

    cmp byte [drv_type], 1
    jne .no_vbe
    mov esi, s_i_vbe
    call con_puts
    movzx eax, byte [VBE_INFO + 5]
    call con_print_dec
    mov al, '.'
    call con_putc
    movzx eax, byte [VBE_INFO + 4]
    call con_print_dec
    mov esi, s_i_mode
    call con_puts
    movzx eax, word [vbe_mode]
    call con_print_hex
    mov esi, s_i_oem
    call con_puts
    movzx esi, word [VBE_INFO + 8]   ; OEM string far pointer -> linear
    shl esi, 4
    movzx eax, word [VBE_INFO + 6]
    add esi, eax
    call con_puts
.no_vbe:
    mov esi, s_i_res
    call con_puts
    mov eax, [fb_w]
    call con_print_dec
    mov esi, s_x
    call con_puts
    mov eax, [fb_h]
    call con_print_dec
    mov esi, s_comma
    call con_puts
    mov eax, [fb_bpp]
    call con_print_dec
    mov esi, s_bpp
    call con_puts
    mov esi, s_i_fb
    call con_puts
    mov eax, [fb_addr]
    call con_print_hex
    mov esi, s_i_pitch
    call con_puts
    mov eax, [fb_pitch]
    call con_print_dec
    mov esi, s_bytes
    call con_puts
    mov esi, s_i_mem
    call con_puts
    mov eax, [mem_kb]
    call con_print_dec
    mov esi, s_kb
    call con_puts
    mov esi, s_i_kernel
    call con_puts
    mov eax, image_end - boot
    call con_print_dec
    mov esi, s_bytes
    call con_puts
    mov al, 10
    jmp con_putc

cmd_time:
    mov esi, s_time
    call con_puts
    mov al, 9
    call rtc_read
    add eax, 2000
    call con_print_dec
    mov al, '-'
    call con_putc
    mov al, 8
    call rtc_read
    call con_print_2d
    mov al, '-'
    call con_putc
    mov al, 7
    call rtc_read
    call con_print_2d
    mov al, ' '
    call con_putc
    mov al, 4
    call rtc_read
    call con_print_2d
    mov al, ':'
    call con_putc
    mov al, 2
    call rtc_read
    call con_print_2d
    mov al, ':'
    call con_putc
    mov al, 0
    call rtc_read
    call con_print_2d
    mov esi, s_rtc
    jmp con_puts

cmd_reboot:
    in al, 0x64
    test al, 2
    jnz cmd_reboot
    mov al, 0xFE                ; pulse the CPU reset line
    out 0x64, al
    lidt [null_idt]             ; fallback: triple fault
    int 3

cmd_halt:
    mov esi, s_halt
    call con_puts
    cli
.h:
    hlt
    jmp .h

; Wait for a key after a full-screen demo, then restore the desktop
wait_and_restore:
    mov eax, 8
    mov ebx, [fb_h]
    sub ebx, 20
    mov edx, s_press_key
    mov esi, 0xFFFFFF
    mov ebp, 0x000000
    call draw_string
    call kbd_getchar
    call draw_desktop
    call con_clear
    ret

; Full-screen colour test: R = x, G = y, B = x xor y
cmd_demo:
    pushad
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
    shl ebp, 16                 ; red
    mov eax, ebx
    shl eax, 8
    xor edx, edx
    div dword [fb_h]
    shl eax, 8
    or ebp, eax                 ; green
    mov eax, ecx
    xor eax, ebx
    and eax, 0xFF
    or eax, ebp                 ; blue
    call [drv_conv]
    call [drv_store]
    inc ecx
    cmp ecx, [fb_w]
    jb .col
    inc ebx
    cmp ebx, [fb_h]
    jb .row
    popad
    jmp wait_and_restore

; Full-screen Mandelbrot set, 20.12 fixed point integer maths
MAXIT equ 96
m_step dd 0
m_cx0  dd 0
m_cy0  dd 0
m_cr   dd 0
m_ci   dd 0

cmd_mandel:
    pushad
    mov eax, 3 * 4096 + 2048    ; 3.5 units across the screen
    xor edx, edx
    div dword [fb_w]
    mov [m_step], eax
    mov eax, [fb_w]
    shr eax, 1
    imul eax, [m_step]
    neg eax
    sub eax, 3072               ; centre x = -0.75
    mov [m_cx0], eax
    mov eax, [fb_h]
    shr eax, 1
    imul eax, [m_step]
    neg eax
    mov [m_cy0], eax
    xor ebx, ebx
.row:
    xor eax, eax
    call pixel_addr
    mov eax, ebx
    imul eax, [m_step]
    add eax, [m_cy0]
    mov [m_ci], eax
    mov eax, [m_cx0]
    mov [m_cr], eax
    mov ecx, [fb_w]
.col:
    push ecx
    push ebx
    push edi
    xor esi, esi                ; zr
    xor ebp, ebp                ; zi
    xor ecx, ecx                ; iteration
.iter:
    mov eax, esi
    imul eax, eax
    sar eax, 12
    mov ebx, eax                ; zr^2
    mov eax, ebp
    imul eax, eax
    sar eax, 12
    mov edx, eax                ; zi^2
    lea edi, [ebx + edx]
    cmp edi, 4 * 4096
    jg .escaped
    mov eax, esi
    imul eax, ebp
    sar eax, 11                 ; 2 * zr * zi
    add eax, [m_ci]
    mov ebp, eax
    mov esi, ebx
    sub esi, edx
    add esi, [m_cr]
    inc ecx
    cmp ecx, MAXIT
    jb .iter
    xor eax, eax                ; inside the set: black
    jmp .plot
.escaped:
    and ecx, 15
    mov eax, [mandel_pal + ecx * 4]
.plot:
    pop edi
    call [drv_conv]
    call [drv_store]
    pop ebx
    pop ecx
    mov eax, [m_step]
    add [m_cr], eax
    dec ecx
    jnz .col
    inc ebx
    cmp ebx, [fb_h]
    jb .row
    popad
    jmp wait_and_restore

mandel_pal:
    dd 0x421E0F, 0x19071A, 0x09012F, 0x040449, 0x000764, 0x0C2C8A, 0x1852B1, 0x397DD1
    dd 0x86B5E5, 0xD3ECF8, 0xF1E9BF, 0xF8C95F, 0xFFAA00, 0xCC8000, 0x995700, 0x6A3403

; -----------------------------------------------------------------------------
;  Data
; -----------------------------------------------------------------------------
null_idt   dw 0
           dd 0
hex_digits db '0123456789ABCDEF'

s_brand    db 'AsmOS', 0
s_title    db 'Terminal', 0
s_vbe_tag  db ' VBE', 0
s_vga_tag  db ' VGA', 0
s_prompt   db 'asmos> ', 0
s_unknown  db 'Unknown command: ', 0
s_banner1  db 'AsmOS 1.0 - 32-bit protected mode, 100% x86 assembly', 10, 0
s_banner2  db 'Type "help" for a list of commands.', 10, 10, 0
s_help     db 'Commands:', 10
           db '  help     this list', 10
           db '  info     display driver, video mode and memory info', 10
           db '  mandel   draw the Mandelbrot set (full screen)', 10
           db '  demo     full-screen colour test pattern', 10
           db '  time     read the CMOS real-time clock', 10
           db '  echo X   print X', 10
           db '  clear    clear the terminal', 10
           db '  about    about AsmOS', 10
           db '  reboot   restart the machine', 10
           db '  halt     stop the CPU', 10, 0
s_about    db 'AsmOS: boot sector, real-mode loader and 32-bit kernel in one', 10
           db 'NASM source file. Drivers: VESA VBE linear framebuffer', 10
           db '(32/24/16 bpp) with VGA mode 13h fallback, PS/2 keyboard,', 10
           db 'CMOS clock. No C, no libraries.', 10, 0
s_i_driver db 'Display driver : ', 0
s_drv_vbe  db 'VESA BIOS Extensions linear framebuffer', 0
s_drv_vga  db 'VGA mode 13h, RGB332 palette', 0
s_i_vbe    db 10, 'VBE version    : ', 0
s_i_mode   db ', mode ', 0
s_i_oem    db 10, 'Video BIOS     : ', 0
s_i_res    db 10, 'Resolution     : ', 0
s_x        db ' x ', 0
s_comma    db ', ', 0
s_bpp      db ' bits per pixel', 0
s_i_fb     db 10, 'Framebuffer    : ', 0
s_i_pitch  db ', pitch ', 0
s_bytes    db ' bytes', 0
s_i_mem    db 10, 'Usable memory  : ', 0
s_kb       db ' KB', 0
s_i_kernel db 10, 'OS image size  : ', 0
s_time     db 'RTC: ', 0
s_rtc      db 10, 0
s_halt     db 'System halted. It is now safe to turn off the computer.', 0
s_press_key db ' Press any key to return ', 0

s_c_help   db 'help', 0
s_c_clear  db 'clear', 0
s_c_cls    db 'cls', 0
s_c_info   db 'info', 0
s_c_time   db 'time', 0
s_c_echo   db 'echo', 0
s_c_mandel db 'mandel', 0
s_c_demo   db 'demo', 0
s_c_about  db 'about', 0
s_c_reboot db 'reboot', 0
s_c_halt   db 'halt', 0

status_str times 32 db 0
num_buf    times 16 db 0
line_buf   times LINE_MAX + 1 db 0

align 512, db 0
image_end:
