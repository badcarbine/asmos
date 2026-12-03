; =============================================================================
;  cam.asm - USB webcam (UVC) viewer with filters for AsmOS
;
;      run cam.bin          find the camera, show what it supports, test
;                           the firmware's USB transfers and, if they work,
;                           show live video
;      run cam.bin info     only the report, no video
;      run cam.bin demo     the video pipeline and filters on a test pattern
;      run cam.bin usb      take over the USB controller, list its devices
;
;  Keys while video runs: 1 normal, 2 grayscale, 3 negative, 4 wave,
;  5 edges, 6 ripple, 7 kaleidoscope, 8 thermal, 9 night vision,
;  0 RGB split; n / space next filter (also sepia, posterize, pixelate,
;  twin), b previous; m mirror, q quit. Extra filters: cam_fx.inc.
;
;  Stage 1. The camera is reached through the firmware's USB stack (the
;  UEFI USB I/O protocol), which AsmOS already relies on for the boot stick.
;  Control and bulk transfers are part of every UEFI USB stack; isochronous
;  transfers (what most laptop cameras stream with) often are not.
;  Stage 2: when the firmware cannot, AsmOS drives the USB controller
;  itself (cam_xhci.inc) and streams isochronously.
;
;  Build: nasm -f bin cam.asm -o cam.bin
; =============================================================================
%include "asmos.inc"

; ---- UEFI ----
ST_BOOT         equ 96          ; system table: boot services
BS_ALLOC_POOL   equ 64
BS_FREE_POOL    equ 72
BS_HANDLE_PROT  equ 152
BS_CONNECT      equ 264
BS_LOCATE_HBUF  equ 312
BS_LOCATE_PROT  equ 320
GOP_BLT         equ 16
GOP_MODE        equ 24
UIO_CONTROL     equ 0           ; EFI_USB_IO_PROTOCOL
UIO_BULK        equ 8
UIO_ISOCH       equ 32
UIO_GET_DEVICE  equ 48
UIO_GET_IFACE   equ 64
UIO_GET_STRING  equ 80
EFI_UNSUPPORTED equ 3           ; (low bits; high bit set = error)
USB_IN          equ 0           ; EFI_USB_DATA_DIRECTION
USB_OUT         equ 1
USB_NODATA      equ 2

%macro DELAY_MS 1
    push rdi
    mov rdi, %1
    api SLEEP
    pop rdi
%endmacro

MAX_W           equ 640         ; largest frame used
MAX_H           equ 480
MAX_FMT         equ 8
MAX_FRAMES      equ 64
MAX_ALTS        equ 16
ISO_PACKETS     equ 32          ; packets per isochronous transfer

FLT_NORMAL      equ 0
FLT_GRAY        equ 1
FLT_NEGATIVE    equ 2
FLT_WAVE        equ 3
FLT_EDGES       equ 4
FLT_FX          equ 5           ; 5.. = cam_fx.inc effects 1..
FLT_COUNT       equ 4 + CF_FILTER_COUNT

; =============================================================================
start:
    mov [args], rsi
    api TEXT_SIZE
    sub edx, 1
    mov [page_rows], edx
    api SYSTEM_TABLE
    mov rax, [rax + ST_BOOT]
    mov [bs], rax
    lea rsi, [s_title]
    call ptitle

    lea rcx, [gop_guid]             ; the screen
    xor edx, edx
    lea r8, [gop]
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_PROT]
    call efi_call
    test rax, rax
    jnz .no_gop
    mov rax, [gop]
    mov rax, [rax + GOP_MODE]
    mov rax, [rax + 8]              ; mode information
    mov ecx, [rax + 4]
    mov [scr_w], ecx
    mov ecx, [rax + 8]
    mov [scr_h], ecx

    mov rsi, [args]
    lea rdi, [w_demo]
    call arg_is
    je demo
%ifdef SELFTEST
    ; test builds only: parse a stored camera descriptor, choose the stream
    lea rsi, [st_cfg]
    lea rdi, [cfg_buf]
    mov ecx, st_cfg_len
    mov [cfg_len], ecx
    rep movsb
    mov byte [vs_iface], 1
    call parse_config
    call show_report
    call pick_frame
    mov eax, [vid_w]
    call pdec
    mov rdi, 'x'
    api PUTC
    mov eax, [vid_h]
    call pdec
    mov rdi, ' '
    api PUTC
    mov dword [max_payload], 3072
    call pick_alt
    movzx eax, byte [sel_alt]
    call pdec
    mov rdi, ' '
    api PUTC
    mov eax, [sel_size]
    call pdec
    call pnl
    ; payloads: a 4x2 frame (16 bytes) in two packets, then the next frame
    mov dword [vid_w], 4
    mov dword [vid_h], 2
    mov dword [frame_size], 16
    mov ecx, 16
    call alloc
    mov [yuy_buf], rax
    mov byte [last_fid], 0xFF
    mov dword [frame_pos], 0
    lea rsi, [st_pk1]
    mov ecx, 2 + 10
    call payload
    lea rsi, [st_pk2]
    mov ecx, 2 + 6
    call payload
    mov eax, [frame_pos]            ; 16 = complete, waiting for the end
    call pdec
    mov rdi, ' '
    api PUTC
    lea rsi, [st_pk3]               ; frame ID flips: frame done
    mov ecx, 2 + 4
    call payload
    mov eax, [frames_done]          ; 1 frame, 4 bytes of the next
    call pdec
    mov rdi, '/'
    api PUTC
    mov eax, [frame_pos]
    call pdec
    mov rdi, '/'
    api PUTC
    mov eax, [short_frames]
    call pdec
    call pnl
    call free_all
    xor eax, eax
    ret
%endif

    mov rsi, [args]
    lea rdi, [w_usb]
    call arg_is
    jne .not_usb
    call usb_list_mode
    jmp .done
.not_usb:
    call find_camera
    jc .done
    call read_config
    jc .done
    call show_report
    mov rsi, [args]
    lea rdi, [w_info]
    call arg_is
    je .done
    call stream_test
.done:
    call xhci_release               ; (if AsmOS had the controller)
    call free_all
    xor eax, eax
    ret
.no_gop:
    lea rsi, [s_no_gop]
    call pbad
    mov eax, 1
    ret

; =============================================================================
;  UEFI calls: RAX = function, RCX/RDX/R8/R9 = arguments 1-4, xargs = 5-10.
;  Preserves RBX, RSI, RDI, RBP, R12-R15 (the firmware does too).
; =============================================================================
efi_call:
    push rbp
    mov rbp, rsp
    and rsp, -16
    sub rsp, 96
    mov r10, [xargs]
    mov [rsp + 32], r10
    mov r10, [xargs + 8]
    mov [rsp + 40], r10
    mov r10, [xargs + 16]
    mov [rsp + 48], r10
    mov r10, [xargs + 24]
    mov [rsp + 56], r10
    mov r10, [xargs + 32]
    mov [rsp + 64], r10
    mov r10, [xargs + 40]
    mov [rsp + 72], r10
    call rax
    mov rsp, rbp
    pop rbp
    ret

; RCX = bytes -> RAX = memory (0 if none), remembered for free_all
alloc:
    push rbx
    mov rdx, rcx
    mov ecx, 2                      ; EfiLoaderData
    lea r8, [pool_tmp]
    mov rax, [bs]
    mov rax, [rax + BS_ALLOC_POOL]
    call efi_call
    test rax, rax
    jnz .fail
    mov rax, [pool_tmp]
    mov ecx, [pool_count]
    cmp ecx, 16
    jae .ret
    lea rbx, [pools]
    mov [rbx + rcx * 8], rax
    inc dword [pool_count]
.ret:
    pop rbx
    ret
.fail:
    xor eax, eax
    pop rbx
    ret

free_all:
    push rbx
.l:
    mov ecx, [pool_count]
    test ecx, ecx
    jz .done
    dec ecx
    mov [pool_count], ecx
    lea rbx, [pools]
    mov rcx, [rbx + rcx * 8]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi_call
    jmp .l
.done:
    pop rbx
    ret

; =============================================================================
;  Finding the camera among the firmware's USB interfaces
; =============================================================================
find_camera:
    call scan_usb
    cmp qword [vs_io], 0
    jne .found
    lea rsi, [s_connecting]         ; the firmware may only have started
    call ps                         ; the devices it needs to boot
    call connect_all
    call pnl
    call scan_usb
    cmp qword [vs_io], 0
    jne .found
    call list_usb
    lea rsi, [s_no_cam]
    call pbad
    stc
    ret
.found:
    call list_usb
    clc
    ret

; Every handle with USB I/O: remember interfaces, find the video ones
scan_usb:
    push rbx
    push r12
    push r13
    mov dword [usb_count], 0
    mov qword [vs_io], 0
    mov qword [vc_io], 0
    mov ecx, 2                      ; ByProtocol
    lea rdx, [usbio_guid]
    xor r8d, r8d
    lea r9, [hcount]
    lea rax, [hbuf]
    mov [xargs], rax
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi_call
    test rax, rax
    jnz .ret
    xor r12d, r12d
.l:
    cmp r12, [hcount]
    jae .free
    mov rbx, [hbuf]
    mov rcx, [rbx + r12 * 8]
    lea rdx, [usbio_guid]
    lea r8, [io_tmp]
    mov rax, [bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi_call
    test rax, rax
    jnz .next
    mov r13, [io_tmp]
    mov rcx, r13                    ; interface descriptor
    lea rdx, [ifd]
    mov rax, [r13 + UIO_GET_IFACE]
    call efi_call
    test rax, rax
    jnz .next
    mov rcx, r13
    lea rdx, [devd]
    mov rax, [r13 + UIO_GET_DEVICE]
    call efi_call
    mov eax, [usb_count]            ; table: io, vid, pid, class, subclass
    cmp eax, 32
    jae .next
    inc dword [usb_count]
    imul eax, eax, 16
    lea rbx, [usb_tab]
    add rbx, rax
    mov [rbx], r13
    mov ax, [devd + 8]
    mov [rbx + 8], ax
    mov ax, [devd + 10]
    mov [rbx + 10], ax
    mov al, [ifd + 5]
    mov [rbx + 12], al
    mov al, [ifd + 6]
    mov [rbx + 13], al
    mov al, [ifd + 2]
    mov [rbx + 14], al
    cmp byte [ifd + 5], 0x0E        ; video class
    jne .next
    cmp byte [ifd + 6], 2           ; streaming
    jne .not_vs
    cmp qword [vs_io], 0
    jne .next
    mov [vs_io], r13
    mov al, [ifd + 2]
    mov [vs_iface], al
    mov ax, [devd + 8]
    mov [cam_vid], ax
    mov ax, [devd + 10]
    mov [cam_pid], ax
    mov al, [devd + 15]             ; product string index
    mov [cam_istr], al
    jmp .next
.not_vs:
    cmp byte [ifd + 6], 1           ; control
    jne .next
    cmp qword [vc_io], 0
    jne .next
    mov [vc_io], r13
    mov al, [ifd + 2]
    mov [vc_iface], al
.next:
    inc r12
    jmp .l
.free:
    mov rcx, [hbuf]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi_call
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; ConnectController(every handle, recursive): what the UEFI shell's
; "connect -r" does, so devices not needed for booting get drivers too
connect_all:
    push rbx
    push r12
    xor ecx, ecx                    ; AllHandles
    xor edx, edx
    xor r8d, r8d
    lea r9, [hcount]
    lea rax, [hbuf]
    mov [xargs], rax
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi_call
    test rax, rax
    jnz .ret
    xor r12d, r12d
.l:
    cmp r12, [hcount]
    jae .free
    mov rbx, [hbuf]
    mov rcx, [rbx + r12 * 8]
    xor edx, edx
    xor r8d, r8d
    mov r9d, 1
    mov rax, [bs]
    mov rax, [rax + BS_CONNECT]
    call efi_call
    inc r12
    jmp .l
.free:
    mov rcx, [hbuf]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi_call
.ret:
    pop r12
    pop rbx
    ret

list_usb:
    lea rsi, [s_usb_list]
    call ps
    mov eax, [usb_count]
    call pdec
    call pnl
    push rbx
    push r12
    xor r12d, r12d
.l:
    cmp r12d, [usb_count]
    jae .done
    imul eax, r12d, 16
    lea rbx, [usb_tab]
    add rbx, rax
    lea rsi, [s_indent4]
    call ps
    movzx eax, word [rbx + 8]
    mov ecx, 4
    call phex
    mov rdi, ':'
    api PUTC
    movzx eax, word [rbx + 10]
    mov ecx, 4
    call phex
    lea rsi, [s_iface]
    call ps
    movzx eax, byte [rbx + 14]
    call pdec
    lea rsi, [s_class]
    call ps
    movzx eax, byte [rbx + 12]
    mov ecx, 2
    call phex
    mov rdi, '/'
    api PUTC
    movzx eax, byte [rbx + 13]
    mov ecx, 2
    call phex
    movzx eax, byte [rbx + 12]
    call class_name
    call ps
    call pnl
    inc r12d
    jmp .l
.done:
    pop r12
    pop rbx
    ret

class_name:                     ; EAX = class -> RSI
    lea rsi, [s_cls_other]
    cmp eax, 0x0E
    jne .1
    lea rsi, [s_cls_video]
.1: cmp eax, 0x03
    jne .2
    lea rsi, [s_cls_hid]
.2: cmp eax, 0x08
    jne .3
    lea rsi, [s_cls_storage]
.3: cmp eax, 0x09
    jne .4
    lea rsi, [s_cls_hub]
.4: cmp eax, 0xE0
    jne .5
    lea rsi, [s_cls_wireless]
.5: cmp eax, 0x01
    jne .6
    lea rsi, [s_cls_audio]
.6: cmp eax, 0xFF
    jne .7
    lea rsi, [s_cls_vendor]
.7: ret

; =============================================================================
;  USB requests through the video streaming interface's USB I/O
; =============================================================================
; RDI = 8-byte setup packet, RSI = data, ECX = length, EDX = direction.
; CF=1 on failure.
control:
    cmp byte [own_hc], 0            ; our own controller driver
    je .firmware
    push rbp
    mov rbp, [cam_dev]
    call xcontrol
    pop rbp
    pushf
    mov eax, [last_cc]
    mov [last_efi], rax
    popf
    ret
.firmware:
    push rbx
    mov [xargs], rsi                ; data
    mov [xargs + 8], rcx            ; length
    lea rax, [usb_status]
    mov [xargs + 16], rax
    mov r8d, edx                    ; direction
    mov rdx, rdi                    ; request
    mov r9d, 1000                   ; timeout (ms)
    mov rcx, [vs_io]
    mov rax, [rcx + UIO_CONTROL]
    call efi_call
    mov [last_efi], rax
    test rax, rax
    jz .ok
    stc
    pop rbx
    ret
.ok:
    clc
    pop rbx
    ret

; The whole configuration descriptor -> cfg (cfg_len bytes)
read_config:
    mov dword [setup], 0x02000680   ; GET_DESCRIPTOR(configuration 0)
    mov dword [setup + 4], 9 << 16  ; index 0, length 9
    lea rdi, [setup]
    lea rsi, [cfg_buf]
    mov ecx, 9
    mov edx, USB_IN
    call control
    jc .fail
    movzx ecx, word [cfg_buf + 2]   ; total length
    cmp ecx, CFG_MAX
    jbe .len
    mov ecx, CFG_MAX
.len:
    mov [cfg_len], ecx
    mov word [setup + 6], cx
    lea rdi, [setup]
    lea rsi, [cfg_buf]
    mov edx, USB_IN
    call control
    jc .fail
    call parse_config
    clc
    ret
.fail:
    lea rsi, [s_cfg_fail]
    call ps
    mov rax, [last_efi]
    call pefi
    call pnl
    stc
    ret

; Walk the configuration: streaming alternate settings and endpoints,
; UVC version, formats and frame sizes
parse_config:
    push rbx
    push r12
    lea rbx, [cfg_buf]
    mov r12d, [cfg_len]
    add r12, rbx                    ; end
    mov byte [cur_iface], 0xFF
    mov byte [cur_class], 0
    mov byte [cur_sub], 0
    mov dword [alt_count], 0
    mov dword [fmt_count], 0
    mov dword [frame_count], 0
.l:
    lea rax, [rbx + 2]
    cmp rax, r12
    ja .done
    movzx ecx, byte [rbx]           ; length
    cmp ecx, 2
    jb .done
    lea rax, [rbx + rcx]
    cmp rax, r12
    ja .done
    mov al, [rbx + 1]               ; type
    cmp al, 4
    je .interface
    cmp al, 5
    je .endpoint
    cmp al, 0x24
    je .class_specific
    jmp .next
.interface:
    mov al, [rbx + 2]
    mov [cur_iface], al
    mov al, [rbx + 5]
    mov [cur_class], al
    mov al, [rbx + 6]
    mov [cur_sub], al
    mov al, [rbx + 3]
    mov [cur_alt], al
    jmp .next
.endpoint:
    mov al, [cur_iface]
    cmp al, [vs_iface]
    jne .next
    cmp byte [cur_class], 0x0E
    jne .next
    mov eax, [alt_count]            ; alt: number, endpoint, type, size
    cmp eax, MAX_ALTS
    jae .next
    inc dword [alt_count]
    lea rdx, [alts]
    lea rdx, [rdx + rax * 8]
    mov al, [cur_alt]
    mov [rdx], al
    mov al, [rbx + 2]
    mov [rdx + 1], al
    mov al, [rbx + 3]
    and al, 3
    mov [rdx + 2], al
    movzx eax, word [rbx + 4]       ; bytes per (micro)frame:
    mov ecx, eax                    ; size * (1 + extra transactions)
    and eax, 0x7FF
    shr ecx, 11
    and ecx, 3
    inc ecx
    imul eax, ecx
    mov [rdx + 4], eax
    jmp .next
.class_specific:
    cmp byte [cur_class], 0x0E
    jne .next
    cmp byte [cur_sub], 1           ; video control header: UVC version
    jne .vs
    cmp byte [rbx + 2], 1
    jne .next
    mov ax, [rbx + 3]
    mov [uvc_ver], ax
    jmp .next
.vs:
    cmp byte [cur_sub], 2
    jne .next
    mov al, [rbx + 2]               ; descriptor subtype
    cmp al, 0x04                    ; uncompressed format
    je .format
    cmp al, 0x06                    ; MJPEG format
    je .format
    cmp al, 0x05                    ; uncompressed frame
    je .frame
    cmp al, 0x07                    ; MJPEG frame
    je .frame
    jmp .next
.format:
    mov edx, [fmt_count]            ; format: index, kind, fourcc
    cmp edx, MAX_FMT
    jae .next
    inc dword [fmt_count]
    lea rdi, [fmts]
    lea rdi, [rdi + rdx * 8]
    mov al, [rbx + 3]
    mov [rdi], al
    mov [rdi + 1], byte 0           ; 0 = uncompressed, 1 = MJPEG
    mov dword [rdi + 4], 'MJPG'
    cmp byte [rbx + 2], 0x06
    jne .fourcc
    mov byte [rdi + 1], 1
    jmp .next
.fourcc:
    mov eax, [rbx + 5]              ; first 4 bytes of the GUID
    mov [rdi + 4], eax
    jmp .next
.frame:
    mov edx, [frame_count]          ; frame: format, index, w, h, interval
    cmp edx, MAX_FRAMES
    jae .next
    inc dword [frame_count]
    lea rdi, [frames]
    shl edx, 4
    add rdi, rdx
    mov ecx, [fmt_count]
    test ecx, ecx
    jz .next
    lea rax, [fmts]
    mov al, [rax + rcx * 8 - 8]     ; belongs to the last format seen
    mov [rdi], al
    mov al, [rbx + 3]
    mov [rdi + 1], al
    mov ax, [rbx + 5]
    mov [rdi + 2], ax
    mov ax, [rbx + 7]
    mov [rdi + 4], ax
    mov eax, [rbx + 21]             ; default frame interval (100 ns)
    mov [rdi + 8], eax
.next:
    movzx eax, byte [rbx]
    add rbx, rax
    jmp .l
.done:
    pop r12
    pop rbx
    ret

; =============================================================================
;  Report
; =============================================================================
show_report:
    push rbx
    push r12
    lea rsi, [s_cam]
    call ps
    call p_product
    lea rsi, [s_open_sp]
    call ps
    movzx eax, word [cam_vid]
    mov ecx, 4
    call phex
    mov rdi, ':'
    api PUTC
    movzx eax, word [cam_pid]
    mov ecx, 4
    call phex
    lea rsi, [s_uvc]
    call ps
    movzx eax, word [uvc_ver]
    shr eax, 8
    call pdec
    mov rdi, '.'
    api PUTC
    movzx eax, byte [uvc_ver]
    shr eax, 4
    call pdec
    lea rsi, [s_close]
    call ps
    call pnl
    lea rsi, [s_alts]               ; streaming alternate settings
    call ps
    movzx eax, byte [vs_iface]
    call pdec
    mov rdi, ':'
    api PUTC
    call pnl
    xor r12d, r12d
.alt:
    cmp r12d, [alt_count]
    jae .formats
    lea rbx, [alts]
    lea rbx, [rbx + r12 * 8]
    lea rsi, [s_alt]
    call ps
    movzx eax, byte [rbx]
    call pdec
    lea rsi, [s_ep]
    call ps
    movzx eax, byte [rbx + 1]
    mov ecx, 2
    call phex
    lea rsi, [s_iso]
    cmp byte [rbx + 2], 1
    je .kind
    lea rsi, [s_bulk]
    cmp byte [rbx + 2], 2
    je .kind
    lea rsi, [s_other_ep]
.kind:
    call ps
    mov eax, [rbx + 4]
    call pdec
    lea rsi, [s_bytes]
    call ps
    call pnl
    inc r12d
    jmp .alt
.formats:
    lea rsi, [s_formats]
    call ps
    xor r12d, r12d
.fmt:
    cmp r12d, [fmt_count]
    jae .done
    lea rbx, [fmts]
    lea rbx, [rbx + r12 * 8]
    lea rsi, [s_indent4]
    call ps
    movzx eax, byte [rbx]
    call pdec
    mov rdi, ':'
    api PUTC
    mov rdi, ' '
    api PUTC
    xor ecx, ecx                    ; fourcc
.cc:
    movzx edi, byte [rbx + 4 + rcx]
    cmp edi, 32
    jb .ccq
    cmp edi, 126
    jbe .ccp
.ccq:
    mov edi, '?'
.ccp:
    api PUTC
    inc ecx
    cmp ecx, 4
    jb .cc
    mov al, [rbx]                   ; its frame sizes
    call show_sizes
    call pnl
    inc r12d
    jmp .fmt
.done:
    pop r12
    pop rbx
    ret

show_sizes:                     ; AL = format index
    push rbx
    push r12
    push r13
    mov r13b, al
    xor r12d, r12d
.l:
    cmp r12d, [frame_count]
    jae .done
    lea rbx, [frames]
    mov eax, r12d
    shl eax, 4
    add rbx, rax
    cmp [rbx], r13b
    jne .next
    mov rdi, ' '
    api PUTC
    movzx eax, word [rbx + 2]
    call pdec
    mov rdi, 'x'
    api PUTC
    movzx eax, word [rbx + 4]
    call pdec
.next:
    inc r12d
    jmp .l
.done:
    pop r13
    pop r12
    pop rbx
    ret

p_product:                      ; the camera's product string, if any
    movzx r8d, byte [cam_istr]
    test r8d, r8d
    jz .none
    mov rcx, [vs_io]
    mov edx, 0x0409
    lea r9, [str_ptr]
    mov rax, [rcx + UIO_GET_STRING]
    call efi_call
    test rax, rax
    jnz .none
    mov rsi, [str_ptr]
.l:
    movzx edi, word [rsi]
    test edi, edi
    jz .free
    cmp edi, 126
    jbe .p
    mov edi, '?'
.p:
    api PUTC
    add rsi, 2
    jmp .l
.free:
    mov rcx, [str_ptr]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi_call
    ret
.none:
    lea rsi, [s_unnamed]
    jmp ps

; =============================================================================
;  Streaming: negotiate a format (UVC probe/commit), pick an alternate
;  setting, then try the transfers
; =============================================================================
stream_test:
    call pick_frame
    jnc .have
    lea rsi, [s_no_yuy2]
    call pbad
    ret
.have:
    lea rsi, [s_using]
    call ps
    mov eax, [vid_w]
    call pdec
    mov rdi, 'x'
    api PUTC
    mov eax, [vid_h]
    call pdec
    lea rsi, [s_yuy2]
    call ps
    call pnl
    call negotiate
    jc .ret
    call pick_alt
    jc .ret
    lea rsi, [s_alt_sel]
    call ps
    movzx eax, byte [sel_alt]
    call pdec
    lea rsi, [s_open_sp]
    call ps
    mov eax, [sel_size]
    call pdec
    lea rsi, [s_bytes]
    call ps
    lea rsi, [s_iso]
    cmp byte [sel_kind], 1
    je .k
    lea rsi, [s_bulk]
.k:
    call ps
    mov rdi, ')'
    api PUTC
    call pnl
    call set_alt
    jc .ret
    cmp byte [sel_kind], 2
    je .bulk
    ; ---- isochronous: does the firmware do it at all? ----
    mov eax, [sel_size]
    imul ecx, eax, ISO_PACKETS
    mov [xfer_size], ecx
    call alloc
    test rax, rax
    jz .nomem
    mov [xfer_buf], rax
    call iso_xfer
    lea rsi, [s_iso_test]
    call ps
    mov rax, [last_efi]
    call pefi
    call pnl
    mov rax, [last_efi]
    test rax, rax
    jnz .iso_failed
    lea rsi, [s_iso_bytes]          ; it worked: show what came back
    call ps
    mov rbx, [xfer_buf]
    xor ecx, ecx
.dump:
    movzx eax, byte [rbx + rcx]
    push rcx
    mov ecx, 2
    call phex
    pop rcx
    mov rdi, ' '
    api PUTC
    inc ecx
    cmp ecx, 24
    jb .dump
    call pnl
    lea rsi, [s_press_video]
    call ps
    api GETKEY
    jmp .video
.iso_failed:
    lea rsi, [s_iso_no]
    call pwarn
    cmp qword [last_efi], 0
    jge .reset
    mov rax, [last_efi]
    and eax, 0xFF
    cmp eax, EFI_UNSUPPORTED
    jne .reset
    mov byte [sel_alt], 0           ; streaming off before handing over
    call set_alt
    jmp stage2
.bulk:
    mov ecx, [max_payload]          ; one payload per bulk transfer
    test ecx, ecx
    jnz .bsize
    mov ecx, MAX_W * MAX_H * 2 + 64
.bsize:
    mov [xfer_size], ecx
    call alloc
    test rax, rax
    jz .nomem
    mov [xfer_buf], rax
    lea rsi, [s_press_video]
    call ps
    api GETKEY
.video:
    call video_init
    jc .reset
    call camera_video
.reset:
    mov byte [sel_alt], 0           ; streaming off
    call set_alt
.ret:
    ret
.nomem:
    lea rsi, [s_nomem]
    call pbad
    jmp .reset

; YUY2 frame to use: 640x480 if offered, else the largest that fits
pick_frame:
    xor edx, edx                    ; best area
    mov byte [sel_fmt], 0
    lea rbx, [frames]
    xor r8d, r8d
.l:
    cmp r8d, [frame_count]
    jae .done
    mov al, [rbx]                   ; its format must be YUY2
    call fmt_is_yuy2
    jne .next
    movzx eax, word [rbx + 2]
    movzx ecx, word [rbx + 4]
    cmp eax, MAX_W
    ja .next
    cmp ecx, MAX_H
    ja .next
    imul eax, ecx
    cmp eax, edx
    jbe .next
    mov edx, eax
    mov al, [rbx]
    mov [sel_fmt], al
    mov al, [rbx + 1]
    mov [sel_frame], al
    movzx eax, word [rbx + 2]
    mov [vid_w], eax
    movzx eax, word [rbx + 4]
    mov [vid_h], eax
    mov eax, [rbx + 8]
    mov [sel_interval], eax
.next:
    add rbx, 16
    inc r8d
    jmp .l
.done:
    cmp byte [sel_fmt], 0
    je .none
    clc
    ret
.none:
    stc
    ret

fmt_is_yuy2:                    ; AL = format index -> ZF=1 if YUY2
    push rbx
    push rcx
    lea rbx, [fmts]
    xor ecx, ecx
.l:
    cmp ecx, [fmt_count]
    jae .no
    cmp [rbx], al
    jne .next
    cmp dword [rbx + 4], 'YUY2'
    jmp .ret
.next:
    add rbx, 8
    inc ecx
    jmp .l
.no:
    or ecx, 1                       ; ZF=0
.ret:
    pop rcx
    pop rbx
    ret

; UVC probe and commit
negotiate:
    mov ecx, 26                     ; control length by UVC version
    cmp word [uvc_ver], 0x0110
    jb .len
    mov ecx, 34
    cmp word [uvc_ver], 0x0150
    jb .len
    mov ecx, 48
.len:
    mov [probe_len], ecx
    lea rdi, [probe]
    push rcx
    xor eax, eax
    mov ecx, 48
    rep stosb
    pop rcx
    mov word [probe], 1             ; hint: keep the frame interval
    mov al, [sel_fmt]
    mov [probe + 2], al
    mov al, [sel_frame]
    mov [probe + 3], al
    mov eax, [sel_interval]
    mov [probe + 4], eax
    mov eax, 0x01000121             ; SET_CUR, VS_PROBE_CONTROL
    call vs_request
    jc .fail
    mov eax, 0x010081A1             ; GET_CUR: what the camera agreed to
    call vs_request
    jc .fail
    mov eax, [probe + 22]
    mov [max_payload], eax
    mov eax, 0x02000121             ; SET_CUR, VS_COMMIT_CONTROL
    call vs_request
    jc .fail
    lea rsi, [s_negotiated]
    call ps
    mov eax, [max_payload]
    call pdec
    lea rsi, [s_bytes]
    call ps
    call pnl
    clc
    ret
.fail:
    lea rsi, [s_neg_fail]
    call ps
    mov rax, [last_efi]
    call pefi
    call pnl
    stc
    ret

vs_request:                     ; EAX = type | request << 8 | value << 16
    mov [setup], eax
    movzx eax, byte [vs_iface]
    mov [setup + 4], ax
    mov ecx, [probe_len]
    mov [setup + 6], cx
    mov edx, USB_OUT
    test byte [setup], 0x80
    jz .dir
    mov edx, USB_IN
.dir:
    lea rdi, [setup]
    lea rsi, [probe]
    jmp control

; Smallest alternate setting that carries the payload (else the largest)
pick_alt:
    mov byte [sel_kind], 0
    xor r8d, r8d
    mov r9d, 0x7FFFFFFF             ; best fitting size
    xor r10d, r10d                  ; largest size
    lea rbx, [alts]
.l:
    cmp r8d, [alt_count]
    jae .done
    movzx eax, byte [rbx + 2]
    cmp eax, 2                      ; bulk: streams in alternate setting 0
    jne .iso
    mov byte [sel_kind], 2
    mov al, [rbx]
    mov [sel_alt], al
    mov al, [rbx + 1]
    mov [sel_ep], al
    mov eax, [rbx + 4]
    mov [sel_size], eax
    clc
    ret
.iso:
    cmp eax, 1
    jne .next
    mov eax, [rbx + 4]
    cmp eax, r10d
    jbe .fit
    mov r10d, eax
    mov r11, rbx
.fit:
    cmp eax, [max_payload]
    jb .next
    cmp eax, r9d
    jae .next
    mov r9d, eax
    mov rcx, rbx
.next:
    add rbx, 8
    inc r8d
    jmp .l
.done:
    test r10d, r10d
    jz .none
    cmp r9d, 0x7FFFFFFF
    jne .take
    mov rcx, r11                    ; nothing big enough: the largest
.take:
    mov byte [sel_kind], 1
    mov al, [rcx]
    mov [sel_alt], al
    mov al, [rcx + 1]
    mov [sel_ep], al
    mov eax, [rcx + 4]
    mov [sel_size], eax
    clc
    ret
.none:
    lea rsi, [s_no_ep]
    call pbad
    stc
    ret

set_alt:                        ; SET_INTERFACE(vs_iface, sel_alt)
    cmp byte [sel_kind], 2
    je .ok                          ; (bulk cameras stay in setting 0)
    mov byte [setup], 0x01
    mov byte [setup + 1], 11
    movzx eax, byte [sel_alt]
    mov [setup + 2], ax
    movzx eax, byte [vs_iface]
    mov [setup + 4], ax
    mov word [setup + 6], 0
    lea rdi, [setup]
    xor esi, esi
    xor ecx, ecx
    mov edx, USB_NODATA
    call control
    jnc .ok
    lea rsi, [s_alt_fail]
    call ps
    mov rax, [last_efi]
    call pefi
    call pnl
    stc
    ret
.ok:
    clc
    ret

iso_xfer:                       ; one isochronous transfer into xfer_buf
    mov rcx, [vs_io]
    movzx edx, byte [sel_ep]
    mov r8, [xfer_buf]
    mov r9d, [xfer_size]
    lea rax, [usb_status]
    mov [xargs], rax
    mov rax, [rcx + UIO_ISOCH]
    call efi_call
    mov [last_efi], rax
    ret

bulk_xfer:                      ; one bulk transfer -> got_len
    mov eax, [xfer_size]
    mov [got_len], rax
    mov rcx, [vs_io]
    movzx edx, byte [sel_ep]
    mov r8, [xfer_buf]
    lea r9, [got_len]
    mov qword [xargs], 1000         ; timeout
    lea rax, [usb_status]
    mov [xargs + 8], rax
    mov rax, [rcx + UIO_BULK]
    call efi_call
    mov [last_efi], rax
    ret

; =============================================================================
;  Live video from the camera: collect UVC payloads into frames
; =============================================================================
camera_video:
    mov dword [frame_pos], 0
    mov byte [last_fid], 0xFF
.l:
    call poll_keys
    cmp byte [quit], 0
    jne .done
    cmp byte [sel_kind], 2
    je .bulk
    call iso_xfer                   ; isochronous: packets at a fixed stride
    test rax, rax
    jnz .err
    mov rsi, [xfer_buf]
    mov r12d, ISO_PACKETS
.pkt:
    mov ecx, [sel_size]
    call payload
    mov eax, [sel_size]
    add rsi, rax
    dec r12d
    jnz .pkt
    jmp .l
.bulk:
    call bulk_xfer
    test rax, rax
    jnz .err
    mov rsi, [xfer_buf]
    mov rcx, [got_len]
    call payload
    jmp .l
.err:
    inc dword [xfer_errors]
    cmp dword [xfer_errors], 200
    jb .l
.done:
    call video_end
    ret

; RSI = payload (UVC header + data), ECX = its length
payload:
    push rsi
    push rcx
    cmp ecx, 2
    jb .ret
    movzx eax, byte [rsi]           ; header length
    cmp eax, 2
    jb .ret
    cmp eax, ecx
    ja .ret
    mov dl, [rsi + 1]               ; flags
    test dl, 0x40                   ; error: drop this frame
    jz .no_err
    mov dword [frame_pos], 0
    jmp .ret
.no_err:
    mov dh, dl
    and dh, 1                       ; frame ID toggles between frames
    cmp dh, [last_fid]
    je .same
    cmp byte [last_fid], 0xFF
    mov [last_fid], dh
    je .same
    call frame_done
.same:
    sub ecx, eax                    ; append the data
    add rsi, rax
    mov eax, [frame_size]
    sub eax, [frame_pos]
    cmp ecx, eax
    jbe .copy
    mov ecx, eax
.copy:
    push rdi
    mov rdi, [yuy_buf]
    mov eax, [frame_pos]
    add rdi, rax
    add [frame_pos], ecx
    rep movsb
    pop rdi
    test dl, 2                      ; end of frame
    jz .ret
    call frame_done
.ret:
    pop rcx
    pop rsi
    ret

frame_done:                     ; a complete frame is shown, a short one dropped
    push rax                        ; (keeps every register)
    push rcx
    push rdx
    push rsi
    push rdi
    mov eax, [frame_pos]
    mov dword [frame_pos], 0
    cmp eax, [frame_size]
    jne .short
    inc dword [frames_done]
%ifndef SELFTEST
    call show_frame
%endif
    jmp .ret
.short:
    inc dword [short_frames]
.ret:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; =============================================================================
;  Demo: an animated YUY2 test pattern through the same pipeline
; =============================================================================
demo:
    mov dword [vid_w], 640
    mov dword [vid_h], 480
    call video_init
    jc .ret
.l:
    call poll_keys
    cmp byte [quit], 0
    jne .done
    call make_pattern
    call show_frame
    mov rdi, 15
    api SLEEP
    jmp .l
.done:
    call video_end
.ret:
    call free_all
    xor eax, eax
    ret

; Plasma colours, a grid (to show the wave) and a moving disc
make_pattern:
    push rbx
    push r12
    push r13
    push r14
    mov rdi, [yuy_buf]
    lea rbx, [sine]
    mov r14d, [tick]
    xor r12d, r12d                  ; y
.row:
    xor r13d, r13d                  ; x (pairs)
.pair:
    lea eax, [r13d + r14d * 2]      ; brightness: two moving waves
    and eax, 255
    movsx edx, byte [rbx + rax]
    lea eax, [r12d * 2]
    sub eax, r14d
    and eax, 255
    movsx eax, byte [rbx + rax]
    add edx, eax
    sar edx, 2
    add edx, 120
    mov eax, r13d                   ; grid lines every 32 pixels
    and eax, 31
    jz .line
    mov eax, r12d
    and eax, 31
    jnz .disc
.line:
    mov edx, 225
.disc:
    mov eax, r14d                   ; disc centre moves in a circle
    shl eax, 1
    and eax, 255
    movsx ecx, byte [rbx + rax]
    add eax, 64
    and eax, 255
    movsx eax, byte [rbx + rax]
    add ecx, ecx
    add ecx, 320
    add eax, 240
    sub ecx, r13d
    sub eax, r12d
    imul ecx, ecx
    imul eax, eax
    add eax, ecx
    cmp eax, 50 * 50
    ja .colour
    mov edx, 235
.colour:
    mov [rdi], dl                   ; Y0, U, Y1, V
    mov [rdi + 2], dl
    mov eax, r13d
    shr eax, 1
    add eax, r14d
    and eax, 255
    movsx eax, byte [rbx + rax]
    sar eax, 1
    add eax, 128
    mov [rdi + 1], al
    mov eax, r12d
    shr eax, 1
    add eax, r14d
    add eax, r14d
    add eax, 64
    and eax, 255
    movsx eax, byte [rbx + rax]
    sar eax, 1
    add eax, 128
    mov [rdi + 3], al
    add rdi, 4
    add r13d, 2
    cmp r13d, [vid_w]
    jb .pair
    inc r12d
    cmp r12d, [vid_h]
    jb .row
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; =============================================================================
;  Display: YUY2 -> colour -> filter -> scale -> screen
; =============================================================================
video_init:
    mov eax, [vid_w]
    imul eax, [vid_h]
    mov [npix], eax
    shl eax, 1
    mov [frame_size], eax
    mov ecx, eax
    call alloc
    mov [yuy_buf], rax
    test rax, rax
    jz .fail
    mov ecx, [npix]
    shl ecx, 2
    call alloc
    mov [rgb_buf], rax
    test rax, rax
    jz .fail
    mov ecx, [npix]
    shl ecx, 2
    call alloc
    mov [out_buf], rax
    test rax, rax
    jz .fail
    mov ecx, [npix]
    call alloc
    mov [gray_buf], rax
    test rax, rax
    jz .fail
    mov eax, [scr_w]                ; scale: as large as fits, at most 3
    xor edx, edx
    div dword [vid_w]
    mov ecx, eax
    mov eax, [scr_h]
    xor edx, edx
    div dword [vid_h]
    cmp eax, ecx
    jbe .s
    mov eax, ecx
.s:
    cmp eax, 3
    jbe .s1
    mov eax, 3
.s1:
    test eax, eax
    jnz .s2
    mov eax, 1
.s2:
    mov [scale], eax
    mov ecx, [vid_w]
    imul ecx, eax
    mov [dst_w], ecx
    mov edx, [vid_h]
    imul edx, eax
    mov [dst_h], edx
    mov eax, [scr_w]
    sub eax, ecx
    jns .x
    xor eax, eax
.x:
    shr eax, 1
    mov [dst_x], eax
    mov eax, [scr_h]
    sub eax, edx
    jns .y
    xor eax, eax
.y:
    shr eax, 1
    mov [dst_y], eax
    mov rax, [out_buf]
    mov [show_buf], rax
    cmp dword [scale], 1
    je .ok
    mov ecx, [dst_w]
    imul ecx, [dst_h]
    shl ecx, 2
    call alloc
    mov [show_buf], rax
    test rax, rax
    jz .fail
.ok:
    api CLEAR_SCREEN                ; (AsmOS redraws its desktop afterwards)
    mov byte [filter], FLT_NORMAL
    clc
    ret
.fail:
    lea rsi, [s_nomem]
    call pbad
    stc
    ret

video_end:
    ret

poll_keys:
    api KEY
    test eax, eax
    jz .ret
    or al, 0x20
    cmp al, 'q'
    jne .1
    mov byte [quit], 1
.1: cmp al, 'm'
    jne .2
    xor byte [mirror], 1
.2: cmp al, 'n'
    je .next
    cmp al, ' '
    je .next
    cmp al, 'b'
    je .back
    cmp al, '0'                     ; 0 = the tenth filter
    jne .3
    mov al, '9' + 1
.3: sub al, '1'
    cmp al, 9
    ja .ret
    mov [filter], al
.ret:
    ret
.next:
    movzx eax, byte [filter]
    inc eax
    cmp eax, FLT_COUNT
    jb .set
    xor eax, eax
.set:
    mov [filter], al
    ret
.back:
    movzx eax, byte [filter]
    dec eax
    jns .set
    mov eax, FLT_COUNT - 1
    jmp .set

show_frame:
    push rbx
    push r12
    push r13
    push r14
    push r15
    inc dword [tick]
    call yuy2_to_rgb
    movzx eax, byte [filter]
    mov rsi, [rgb_buf]              ; (normal: no copy)
    cmp eax, FLT_GRAY
    jne .f2
    call f_gray
.f2:
    cmp eax, FLT_NEGATIVE
    jne .f3
    call f_negative
.f3:
    cmp eax, FLT_WAVE
    jne .f4
    call f_wave
.f4:
    cmp eax, FLT_EDGES
    jne .f5
    call f_edges
.f5:
    cmp eax, FLT_FX                 ; the cam_fx.inc effects
    jb .scaled
    lea r9d, [rax - FLT_FX + 1]
    mov rdi, [rgb_buf]
    mov rsi, [out_buf]
    mov edx, [vid_w]
    mov ecx, [vid_h]
    mov r8d, [tick]
    call cf_apply
    mov rsi, [out_buf]
.scaled:                        ; RSI = picture to show
    cmp dword [scale], 1
    je .blt
    call upscale
    mov rsi, [show_buf]
.blt:
    mov rcx, [gop]                  ; Blt(buffer to video)
    mov rdx, rsi
    mov r8d, 2
    xor r9d, r9d
    mov qword [xargs], 0            ; source y
    mov eax, [dst_x]
    mov [xargs + 8], rax
    mov eax, [dst_y]
    mov [xargs + 16], rax
    mov eax, [dst_w]
    mov [xargs + 24], rax
    mov eax, [dst_h]
    mov [xargs + 32], rax
    mov eax, [dst_w]
    shl eax, 2
    mov [xargs + 40], rax           ; bytes per row
    mov rax, [gop]
    mov rax, [rax + GOP_BLT]
    call efi_call
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; YUY2 (Y0 U Y1 V) -> 0x00RRGGBB per pixel, mirrored if asked
yuy2_to_rgb:
    push rax
    mov rsi, [yuy_buf]
    mov rdi, [rgb_buf]
    xor r12d, r12d                  ; y
.row:
    mov r13d, [vid_w]               ; destination step: +4 or -4
    mov r14, 4
    cmp byte [mirror], 0
    je .fwd
    mov r14, -4
    mov eax, r12d
    imul eax, [vid_w]
    add eax, [vid_w]
    dec eax
    mov rdi, [rgb_buf]
    lea rdi, [rdi + rax * 4]
.fwd:
.pair:
    movzx r8d, byte [rsi + 1]       ; U - 128, V - 128
    sub r8d, 128
    movzx r9d, byte [rsi + 3]
    sub r9d, 128
    imul r10d, r9d, 359             ; red, green, blue offsets
    sar r10d, 8
    imul eax, r8d, 88
    imul ecx, r9d, 183
    add eax, ecx
    sar eax, 8
    mov r11d, eax
    imul r15d, r8d, 454
    sar r15d, 8
    movzx eax, byte [rsi]
    call .pixel
    movzx eax, byte [rsi + 2]
    call .pixel
    add rsi, 4
    sub r13d, 2
    jg .pair
    inc r12d
    cmp r12d, [vid_h]
    jb .row
    pop rax
    ret
.pixel:                         ; EAX = Y -> one pixel at RDI
    lea ecx, [eax + r10d]           ; red
    call .clamp
    mov edx, ecx
    shl edx, 16
    mov ecx, eax                    ; green
    sub ecx, r11d
    call .clamp
    shl ecx, 8
    or edx, ecx
    lea ecx, [eax + r15d]           ; blue
    call .clamp
    or edx, ecx
    mov [rdi], edx
    add rdi, r14
    ret
.clamp:                         ; ECX -> 0..255
    test ecx, ecx
    jns .c1
    xor ecx, ecx
.c1:
    cmp ecx, 255
    jbe .c2
    mov ecx, 255
.c2:
    ret

f_gray:                         ; rgb -> out, RSI = out
    push rax
    mov rsi, [rgb_buf]
    mov rdi, [out_buf]
    mov ecx, [npix]
.l:
    mov eax, [rsi]
    call luma
    imul eax, eax, 0x010101
    mov [rdi], eax
    add rsi, 4
    add rdi, 4
    dec ecx
    jnz .l
    mov rsi, [out_buf]
    pop rax
    ret

luma:                           ; EAX = 0xRRGGBB -> EAX = 0..255
    push rdx
    push rbx
    movzx edx, al                   ; blue
    imul ebx, edx, 29
    movzx edx, ah                   ; green
    imul edx, edx, 150
    add ebx, edx
    shr eax, 16
    movzx eax, al                   ; red
    imul eax, eax, 77
    add eax, ebx
    shr eax, 8
    pop rbx
    pop rdx
    ret

f_negative:
    push rax
    mov rsi, [rgb_buf]
    mov rdi, [out_buf]
    mov ecx, [npix]
.l:
    mov eax, [rsi]
    xor eax, 0x00FFFFFF
    mov [rdi], eax
    add rsi, 4
    add rdi, 4
    dec ecx
    jnz .l
    mov rsi, [out_buf]
    pop rax
    ret

; Each row slides sideways and each column up and down by sine waves that
; move with time: out(x, y) = in(x + A sin(4y + 3t), y + A sin(4x + 2t))
WAVE_AMP equ 14
f_wave:
    push rax
    lea rbx, [sine]
    mov rdi, [gray_buf]             ; (reused) vertical shift per column
    xor ecx, ecx
.col:
    mov eax, [tick]
    add eax, eax
    lea eax, [ecx * 4 + eax]
    and eax, 255
    movsx eax, byte [rbx + rax]
    imul eax, eax, WAVE_AMP
    sar eax, 7
    mov [rdi + rcx], al
    inc ecx
    cmp ecx, [vid_w]
    jb .col
    mov rdi, [out_buf]
    xor r12d, r12d                  ; y
.row:
    mov eax, [tick]                 ; horizontal shift for this row
    imul eax, eax, 3
    lea eax, [r12d * 4 + eax]
    and eax, 255
    movsx eax, byte [rbx + rax]
    imul eax, eax, WAVE_AMP
    sar eax, 7
    mov r14d, eax
    xor r13d, r13d                  ; x
.px:
    lea eax, [r13d + r14d]          ; source x, clamped
    test eax, eax
    jns .x1
    xor eax, eax
.x1:
    cmp eax, [vid_w]
    jb .x2
    mov eax, [vid_w]
    dec eax
.x2:
    mov r8, [gray_buf]              ; source y, clamped
    movsx edx, byte [r8 + r13]
    add edx, r12d
    test edx, edx
    jns .y1
    xor edx, edx
.y1:
    cmp edx, [vid_h]
    jb .y2
    mov edx, [vid_h]
    dec edx
.y2:
    imul edx, [vid_w]
    add eax, edx
    mov rsi, [rgb_buf]
    mov eax, [rsi + rax * 4]
    mov [rdi], eax
    add rdi, 4
    inc r13d
    cmp r13d, [vid_w]
    jb .px
    inc r12d
    cmp r12d, [vid_h]
    jb .row
    mov rsi, [out_buf]
    pop rax
    ret

; Edges: brightness differences across and down, drawn as glowing cyan
f_edges:
    push rax
    mov rsi, [rgb_buf]              ; brightness of every pixel
    mov rdi, [gray_buf]
    mov ecx, [npix]
.g:
    mov eax, [rsi]
    call luma
    mov [rdi], al
    add rsi, 4
    inc rdi
    dec ecx
    jnz .g
    mov rsi, [gray_buf]
    mov rdi, [out_buf]
    mov r8d, [vid_w]
    xor r12d, r12d
.row:
    xor r13d, r13d
.px:
    xor eax, eax
    test r12d, r12d                 ; (the border stays black)
    jz .put
    mov edx, [vid_h]
    dec edx
    cmp r12d, edx
    jae .put
    test r13d, r13d
    jz .put
    lea edx, [r8d - 1]
    cmp r13d, edx
    jae .put
    mov eax, r12d
    imul eax, r8d
    add eax, r13d
    movzx ecx, byte [rsi + rax + 1]     ; right - left
    movzx edx, byte [rsi + rax - 1]
    sub ecx, edx
    mov edx, ecx
    neg edx
    cmovs edx, ecx
    mov r9d, edx
    mov rdx, rax                        ; below - above
    add rdx, r8
    movzx ecx, byte [rsi + rdx]
    mov rdx, rax
    sub rdx, r8
    movzx edx, byte [rsi + rdx]
    sub ecx, edx
    mov edx, ecx
    neg edx
    cmovs edx, ecx
    add edx, r9d
    shl edx, 1
    cmp edx, 255
    jbe .e
    mov edx, 255
.e:
    mov eax, edx                        ; cyan glow: R = e/3, G = B = e
    imul eax, eax, 0x0101
    xor ecx, ecx
    mov cl, dl
    imul ecx, ecx, 85
    shr ecx, 8
    shl ecx, 16
    or eax, ecx
.put:
    mov [rdi], eax
    add rdi, 4
    inc r13d
    cmp r13d, r8d
    jb .px
    inc r12d
    cmp r12d, [vid_h]
    jb .row
    mov rsi, [out_buf]
    pop rax
    ret

; RSI = picture -> show_buf, each pixel repeated scale x scale times
upscale:
    push rax
    mov rdi, [show_buf]
    mov r8d, [scale]
    xor r12d, r12d                  ; source row
.row:
    mov r13d, r8d                   ; the row, scale times
.rep:
    push rsi
    mov ecx, [vid_w]
.px:
    mov eax, [rsi]
    mov edx, r8d
.dup:
    mov [rdi], eax
    add rdi, 4
    dec edx
    jnz .dup
    add rsi, 4
    dec ecx
    jnz .px
    pop rsi
    dec r13d
    jnz .rep
    mov eax, [vid_w]
    lea rsi, [rsi + rax * 4]
    inc r12d
    cmp r12d, [vid_h]
    jb .row
    pop rax
    ret

; =============================================================================
;  Stage 2: AsmOS drives the USB controller
; =============================================================================
; Take the controller from the firmware -> CF=1 (with a message) if not
take_controller:
    call xhci_find
    jnc .found
    lea rsi, [s_x_nohc]
    call pbad
    stc
    ret
.found:
    lea rsi, [s_x_at]
    call ps
    mov eax, [x_pci]
    call p_bdf
    call pnl
    call xhci_take
    jnc .ok
    lea rsi, [s_x_fail]
    call pbad
    stc
    ret
.ok:
    lea rsi, [s_x_running]
    call ps
    mov eax, [x_ports]
    call pdec
    lea rsi, [s_x_ports]
    call ps
    mov eax, [x_slots]
    call pdec
    lea rsi, [s_x_slots]
    call ps
    mov eax, [x_csz]
    call pdec
    lea rsi, [s_x_ctx]
    call ps
    call pnl
    call xhci_enumerate
    call xhci_list
    clc
    ret

usb_list_mode:
    lea rsi, [s_x_warn]
    call ps
    api GETKEY
    or al, 0x20
    cmp al, 'q'
    je .ret
    call take_controller
%ifdef ISO_TEST
    jc .ret
    call iso_selftest
%endif
.ret:
    lea rsi, [s_x_remount_soon]
    jmp ps

%ifdef ISO_TEST
; Test builds only: stream to the first device with an isochronous
; endpoint (QEMU's USB sound card) to exercise the isochronous path
iso_selftest:
    xor r12d, r12d
.dev:
    cmp r12d, [dev_count]
    jae .none
    imul eax, r12d, DEV_SIZE
    lea rbp, [dev_tab]
    add rbp, rax
    call get_config
    jc .next
    call find_iso_any
    jnc .found
.next:
    inc r12d
    jmp .dev
.none:
    lea rsi, [st_noiso]
    jmp ps
.found:
    mov [cam_dev], rbp
    lea rsi, [xcfg_buf]
    lea rdi, [cfg_buf]
    mov ecx, [xcfg_len]
    mov [cfg_len], ecx
    rep movsb
    mov al, [cfg_buf + 5]
    call set_config_al
    call iso_configure
    lea rsi, [st_cfgep]
    call ps
    mov eax, [last_cc]
    call pdec
    mov byte [sel_kind], 1
    call set_alt
    mov byte [frame_size], 0
    call iso_start
    mov r13d, 2000                  ; 2 s of events
.l:
    call evt_next
    jz .idle
    mov eax, [ev3]
    shr eax, 10
    and eax, 63
    cmp eax, T_EV_XFER
    jne .l
    call iso_event
    jmp .l
.idle:
    DELAY_MS 1
    dec r13d
    jnz .l
    mov byte [streaming], 0
    lea rsi, [st_isoev]
    call ps
    mov eax, [iso_events]
    call pdec
    lea rsi, [st_esit]
    call ps
    mov eax, [iso_esit]
    call pdec
    lea rsi, [st_ival]
    call ps
    mov eax, [iso_ival]
    call pdec
    call pnl
    lea rsi, [s_st_codes]
    call ps
    xor ecx, ecx
.cc:
    lea rax, [cc_counts]
    mov eax, [rax + rcx * 4]
    test eax, eax
    jz .ccn
    push rax
    mov eax, ecx
    call pdec
    mov rdi, '='
    api PUTC
    pop rax
    call pdec
    mov rdi, ' '
    api PUTC
.ccn:
    inc ecx
    cmp ecx, 64
    jb .cc
    jmp pnl

find_iso_any:                   ; xcfg_buf: an isochronous endpoint -> sel_*
    lea rsi, [xcfg_buf]
    mov ecx, [xcfg_len]
    add rcx, rsi
.l:
    lea rax, [rsi + 2]
    cmp rax, rcx
    ja .no
    movzx eax, byte [rsi]
    cmp eax, 2
    jb .no
    cmp byte [rsi + 1], 4
    jne .ep
    mov al, [rsi + 2]
    mov [vs_iface], al
    mov al, [rsi + 3]
    mov [sel_alt], al
    jmp .next
.ep:
    cmp byte [rsi + 1], 5
    jne .next
    mov al, [rsi + 3]
    and al, 3
    cmp al, 1
    jne .next
    mov al, [rsi + 2]
    mov [sel_ep], al
    clc
    ret
.next:
    movzx eax, byte [rsi]
    add rsi, rax
    jmp .l
.no:
    stc
    ret
%endif

stage2:
    lea rsi, [s_x_stage2]
    call ps
    lea rsi, [s_x_warn]
    call ps
    api GETKEY
    or al, 0x20
    cmp al, 'q'
    je .ret
    call take_controller
    jc .ret
    cmp qword [cam_dev], 0
    jne .cam
    lea rsi, [s_x_nocam]
    call pbad
    ret
.cam:
    call parse_config               ; its configuration, read by us
    mov rbp, [cam_dev]
    mov al, [cfg_buf + 5]
    call set_config_al
    jnc .configured
    lea rsi, [s_x_setcfg]
    call pbad
    ret
.configured:
    call pick_frame
    jnc .frame
    lea rsi, [s_no_yuy2]
    call pbad
    ret
.frame:
    call negotiate
    jc .ret
    call pick_alt
    jc .ret
    cmp byte [sel_kind], 1
    je .iso
    lea rsi, [s_x_bulk]
    call pbad
    ret
.iso:
    call iso_configure
    jnc .ep_ok
    lea rsi, [s_x_epfail]
    call ps
    mov eax, [last_cc]
    call pdec
    call pnl
    ret
.ep_ok:
    call set_alt
    jc .ret
    lea rsi, [s_x_stream]
    call ps
    movzx eax, byte [sel_alt]
    call pdec
    lea rsi, [s_x_ep]
    call ps
    movzx eax, byte [sel_ep]
    mov ecx, 2
    call phex
    lea rsi, [s_x_esit]
    call ps
    mov eax, [iso_esit]
    call pdec
    lea rsi, [s_x_ival]
    call ps
    mov eax, [iso_ival]
    call pdec
    call pnl
    lea rsi, [s_press_video]
    call ps
    api GETKEY
    call video_init
    jc .ret
    call xhci_video
    call show_stats
.ret:
    ret

; Stream until q, nothing arrives for 10 s, or 5 minutes have passed
xhci_video:
    rdtsc                           ; time stamp counter ticks per ms
    mov r12d, eax
    mov r13d, edx
    DELAY_MS 50
    rdtsc
    shl rdx, 32
    or rax, rdx
    shl r13, 32
    or r12, r13
    sub rax, r12
    xor edx, edx
    mov ecx, 50
    div rcx
    mov [tsc_ms], rax
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [t_start], rax
    mov dword [frame_pos], 0
    mov byte [last_fid], 0xFF
    call iso_start
.loop:
    mov r12d, 256                   ; events, then a look at the keyboard
.ev:
    call evt_next
    jz .keys
    mov eax, [ev3]
    shr eax, 10
    and eax, 63
    cmp eax, T_EV_XFER
    jne .ev_next
    call iso_event
.ev_next:
    dec r12d
    jnz .ev
.keys:
    call poll_keys
    cmp byte [quit], 0
    jne .stop
    rdtsc                           ; seconds since the start
    shl rdx, 32
    or rax, rdx
    sub rax, [t_start]
    xor edx, edx
    mov rcx, [tsc_ms]
    test rcx, rcx
    jz .loop
    div rcx
    cmp rax, 300000                 ; 5 minutes
    jae .stop
    cmp rax, 10000                  ; 10 s without a single frame
    jb .loop
    cmp dword [frames_done], 0
    je .stop
    jmp .loop
.stop:
    mov byte [streaming], 0
    ret

; After the video: what happened (shown on the cleared screen)
show_stats:
    mov dword [lines], 0
    lea rsi, [s_st_frames]
    call ps
    mov eax, [frames_done]
    call pdec
    lea rsi, [s_st_short]
    call ps
    mov eax, [short_frames]
    call pdec
    lea rsi, [s_st_events]
    call ps
    mov eax, [iso_events]
    call pdec
    lea rsi, [s_st_bytes]
    call ps
    mov rax, [iso_bytes]
    call pdec
    call pnl
    lea rsi, [s_st_codes]
    call ps
    xor ecx, ecx
.cc:
    lea rax, [cc_counts]
    mov eax, [rax + rcx * 4]
    test eax, eax
    jz .next
    push rax
    mov eax, ecx
    call pdec
    mov rdi, '='
    api PUTC
    pop rax
    call pdec
    mov rdi, ' '
    api PUTC
.next:
    inc ecx
    cmp ecx, 64
    jb .cc
    call pnl
    lea rsi, [s_st_codes2]
    call ps
    lea rsi, [s_x_remount]
    jmp ps

p_bdf:                          ; EAX = bus/dev/fn << 8 -> "bb:dd.f"
    push rax
    shr eax, 16
    and eax, 0xFF
    mov ecx, 2
    call phex
    mov rdi, ':'
    api PUTC
    mov eax, [rsp]
    shr eax, 11
    and eax, 31
    mov ecx, 2
    call phex
    mov rdi, '.'
    api PUTC
    pop rax
    shr eax, 8
    and eax, 7
    mov ecx, 1
    jmp phex

%include "cam_xhci.inc"

; =============================================================================
;  Output (with a pause at the end of each screen)
; =============================================================================
ps:
    call page_check
    push rdi
    push rsi
    mov rdi, rsi
    api PUTS
.l:
    lodsb
    test al, al
    jz .done
    cmp al, 10
    jne .l
    inc dword [lines]
    jmp .l
.done:
    pop rsi
    pop rdi
    ret

pnl:
    call page_check
    push rdi
    mov rdi, 10
    api PUTC
    pop rdi
    inc dword [lines]
    ret

page_check:
    push rax
    mov eax, [lines]
    cmp eax, [page_rows]
    pop rax
    jb .ret
    push rdi
    push rax
    lea rdi, [s_page]
    api PUTS
    api GETKEY
    api CLEAR_TEXT
    mov dword [lines], 0
    pop rax
    pop rdi
.ret:
    ret

pcolor:                         ; RSI = text, EDI = colour, then newline
    api COLOR
    call ps
    mov rdi, 0xD8DEE9
    api COLOR
    jmp pnl
ptitle:
    mov edi, 0xFFD166
    jmp pcolor
pbad:
    mov edi, 0xFF6B6B
    jmp pcolor
pwarn:
    mov edi, 0xFFB86C
    jmp pcolor

pdec:
    push rdi
    mov edi, eax
    api PRINT_DEC
    pop rdi
    ret

phex:                           ; EAX, ECX digits
    push rax
    push rbx
    push rcx
    push rdx
    push rdi
    mov edx, eax
    mov ebx, ecx
.l:
    dec ebx
    js .done
    mov eax, edx
    push rcx
    lea ecx, [rbx * 4]
    shr eax, cl
    pop rcx
    and eax, 15
    lea rdi, [hexd]
    movzx edi, byte [rdi + rax]
    api PUTC
    jmp .l
.done:
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

pefi:                           ; RAX = EFI status
    test rax, rax
    jnz .err
    lea rsi, [s_efi_ok]
    jmp ps
.err:
    push rax
    lea rsi, [s_efi_err]
    call ps
    pop rax
    and eax, 0xFF
    push rax
    call pdec
    pop rax
    lea rsi, [s_e_unsup]
    cmp eax, 3
    je .name
    lea rsi, [s_e_dev]
    cmp eax, 7
    je .name
    lea rsi, [s_e_param]
    cmp eax, 2
    je .name
    lea rsi, [s_e_timeout]
    cmp eax, 18
    je .name
    lea rsi, [s_close]
.name:
    jmp ps

arg_is:                         ; ZF=1 if the argument at RSI is the word at RDI
    push rsi
    push rdi
.l:
    mov al, [rdi]
    test al, al
    jz .end
    mov ah, [rsi]
    or ah, 0x20
    cmp al, ah
    jne .ret
    inc rsi
    inc rdi
    jmp .l
.end:
    mov al, [rsi]
    test al, al
    jz .ret
    cmp al, ' '
.ret:
    pop rdi
    pop rsi
    ret

; =============================================================================
;  Data
; =============================================================================
hexd        db '0123456789ABCDEF'
s_title     db 'USB webcam viewer - stage 2 (v2)', 0
s_no_gop    db '  No graphics output protocol.', 0
s_connecting db '  No camera yet; asking the firmware to start every USB device...', 0
s_usb_list  db '  USB interfaces the firmware offers: ', 0
s_indent4   db '    ', 0
s_iface     db '  interface ', 0
s_class     db ', class ', 0
s_cls_other db '', 0
s_cls_video db ' video', 0
s_cls_hid   db ' keyboard/mouse (HID)', 0
s_cls_storage db ' storage', 0
s_cls_hub   db ' hub', 0
s_cls_wireless db ' wireless (Bluetooth)', 0
s_cls_audio db ' audio', 0
s_cls_vendor db ' vendor-specific', 0
s_no_cam    db '  No USB video camera found. (Is it switched off with a key or in the firmware setup?)', 0
s_cfg_fail  db '  Could not read the camera descriptors: ', 0
s_cam       db '  Camera: ', 0
s_unnamed   db '(no name)', 0
s_open_sp   db ' (', 0
s_close     db ')', 0
s_uvc       db ', UVC ', 0
s_alts      db '  Video streaming interface ', 0
s_alt       db '    setting ', 0
s_ep        db ': endpoint 0x', 0
s_iso       db ' isochronous, ', 0
s_bulk      db ' bulk, ', 0
s_other_ep  db ' other, ', 0
s_bytes     db ' bytes', 0
s_formats   db '  Formats and frame sizes:', 10, 0
s_no_yuy2   db '  No uncompressed YUY2 format up to 640x480 (MJPEG needs a decoder: later stage).', 0
s_using     db '  Using ', 0
s_yuy2      db ' YUY2', 0
s_negotiated db '  Format agreed with the camera; payload up to ', 0
s_neg_fail  db '  The camera did not accept the format (probe/commit): ', 0
s_alt_sel   db '  Streaming setting ', 0
s_alt_fail  db '  Could not select the streaming setting: ', 0
s_no_ep     db '  The camera has no streaming endpoint.', 0
s_iso_test  db '  Firmware isochronous transfer: ', 0
s_iso_bytes db '  First bytes received: ', 0
s_iso_no    db '  The firmware cannot do isochronous transfers for us.', 0
s_iso_unsup db '  ("unsupported": its USB driver lacks them. Live video will need an', 10
            db '   AsmOS USB controller driver - stage 2. Try "run cam.bin demo" for the filters.)', 10, 0
s_press_video db '  Press a key for video. Keys: 1-9, 0 filters, n next, b back, m mirror, q quit', 10, 0
s_nomem     db '  Not enough memory.', 0
s_efi_ok    db 'OK', 0
s_efi_err   db 'error ', 0
s_e_unsup   db ' (unsupported)', 0
s_e_dev     db ' (device error)', 0
s_e_param   db ' (invalid parameter)', 0
s_e_timeout db ' (timeout)', 0
s_page      db '-- more: press a key --', 0
w_demo      db 'demo', 0
w_info      db 'info', 0
w_usb       db 'usb', 0
s_x_remount_soon db '  (The controller goes back to the firmware now: then "disks" and "mount N".)', 10, 0
%ifdef ISO_TEST
st_noiso    db '  no isochronous endpoint found', 10, 0
st_cfgep    db '  configure endpoint: code ', 0
st_isoev    db 10, '  isochronous events: ', 0
st_esit     db ', bytes per interval ', 0
st_ival     db ', interval code ', 0
%endif
s_x_stage2  db 10, '  Stage 2: AsmOS can drive the USB controller itself and stream from the camera.', 10, 0
s_x_warn    db '  While it does, the USB stick (and any USB keyboard) belong to AsmOS, not the', 10
            db '  firmware. Afterwards type "disks" and "mount N" to use the stick again.', 10
            db '  If the keyboard stops answering, the video stops by itself after 5 minutes.', 10
            db '  Press a key to go on, q to cancel.', 10, 0
s_x_nohc    db '  No xHCI USB controller found (or no firmware handle for it).', 0
s_x_at      db '  USB controller (xHCI) at PCI ', 0
s_x_fail    db '  The controller did not reset or start.', 0
s_x_running db '  Controller running: ', 0
s_x_ports   db ' ports, ', 0
s_x_slots   db ' device slots, ', 0
s_x_ctx     db '-byte contexts', 0
s_x_devs    db '  Devices found: ', 0
s_x_port    db '    port ', 0
s_x_via     db ' via hub port ', 0
s_x_cam     db '  <- camera', 0
s_x_nocam   db '  The camera did not show up on the controller (behind a second hub?).', 0
s_x_setcfg  db '  The camera did not accept its configuration.', 0
s_x_bulk    db '  This camera streams with bulk transfers (stage 1 handles those).', 0
s_x_epfail  db '  The controller refused the streaming endpoint: completion code ', 0
s_x_stream  db '  Streaming: setting ', 0
s_x_ep      db ', endpoint 0x', 0
s_x_esit    db ', ', 0
s_x_ival    db ' bytes per interval, interval code ', 0
s_x_remount db '  The USB controller is back with the firmware: type "disks", then "mount N".', 10, 0
s_st_frames db '  Frames shown ', 0
s_st_short  db ', incomplete ', 0
s_st_events db ', packets ', 0
s_st_bytes  db ', bytes ', 0
s_st_codes  db '  Packet results (code=count): ', 0
s_st_codes2 db '  (1 ok, 13 short, 23 missed, 14/15 ring empty/full, 4 transaction error, 3 babble)', 10, 0
speed_names:                    ; 16 bytes each, by xHCI speed code
    db ' ?             ', 0
    db ' full speed    ', 0
    db ' low speed     ', 0
    db ' high speed    ', 0
    db ' super speed   ', 0
    db ' super speed+  ', 0
    db ' ?             ', 0
    db ' ?             ', 0
pciio_guid:                     ; EFI_PCI_IO_PROTOCOL
    dd 0x4CF5B200
    dw 0x68B8, 0x4CA5
    db 0x9E, 0xEC, 0xB2, 0x3E, 0x3F, 0x50, 0x02, 0x9A

gop_guid:
    dd 0x9042A9DE
    dw 0x23DC, 0x4A38
    db 0x96, 0xFB, 0x7A, 0xDE, 0xD0, 0x80, 0x51, 0x6A
usbio_guid:                     ; EFI_USB_IO_PROTOCOL
    dd 0x2B2F68D6
    dw 0x0CD2, 0x44CF
    db 0x8E, 0x8B, 0xBB, 0xA2, 0x0B, 0x1B, 0x5B, 0x75

%include "cam_sine.inc"
%include "cam_fx.inc"
%ifdef SELFTEST
st_pk1 db 2, 0x80, 1,2,3,4,5,6,7,8,9,10
st_pk2 db 2, 0x80, 11,12,13,14,15,16
st_pk3 db 2, 0x81, 1,2,3,4
%include "cam_selftest.inc"
%endif

CFG_MAX     equ 4096
align 8
args        dq 0
bs          dq 0
gop         dq 0
xargs       times 6 dq 0
pool_tmp    dq 0
pools       times 16 dq 0
hbuf        dq 0
hcount      dq 0
io_tmp      dq 0
vs_io       dq 0
vc_io       dq 0
str_ptr     dq 0
last_efi    dq 0
got_len     dq 0
xfer_buf    dq 0
yuy_buf     dq 0
rgb_buf     dq 0
out_buf     dq 0
gray_buf    dq 0
show_buf    dq 0
pool_count  dd 0
page_rows   dd 24
lines       dd 0
usb_count   dd 0
usb_status  dd 0
scr_w       dd 0
scr_h       dd 0
cfg_len     dd 0
alt_count   dd 0
fmt_count   dd 0
frame_count dd 0
vid_w       dd 0
vid_h       dd 0
npix        dd 0
frame_size  dd 0
frame_pos   dd 0
sel_interval dd 0
sel_size    dd 0
max_payload dd 0
probe_len   dd 0
xfer_size   dd 0
xfer_errors dd 0
short_frames dd 0
frames_done dd 0
scale       dd 1
dst_w       dd 0
dst_h       dd 0
dst_x       dd 0
dst_y       dd 0
tick        dd 0
cam_vid     dw 0
cam_pid     dw 0
uvc_ver     dw 0
vs_iface    db 0
vc_iface    db 0
cam_istr    db 0
cur_iface   db 0
cur_alt     db 0
cur_class   db 0
cur_sub     db 0
sel_fmt     db 0
sel_frame   db 0
sel_alt     db 0
sel_ep      db 0
sel_kind    db 0
last_fid    db 0
filter      db 0
mirror      db 0
quit        db 0
align 8
setup       times 8 db 0
probe       times 48 db 0
devd        times 18 db 0
ifd         times 9 db 0
align 8
usb_tab     times 32 * 16 db 0
alts        times MAX_ALTS * 8 db 0
fmts        times MAX_FMT * 8 db 0
frames      times MAX_FRAMES * 16 db 0
cfg_buf     times CFG_MAX db 0
xcfg_buf    times CFG_MAX db 0
align 8
x_base      dq 0
x_op        dq 0
x_rt        dq 0
x_db        dq 0
x_handle    dq 0
x_disc_status dq 0
x_dcbaa     dq 0
x_input     dq 0
x_data      dq 0
cmd_ring    dq 0
evt_ring    dq 0
evt_erst    dq 0
iso_ring    dq 0
iso_bufs    dq 0
iso_bytes   dq 0
cam_dev     dq 0
tsc_ms      dq 0
t_start     dq 0
loc_seg     dq 0
loc_bus     dq 0
loc_dev     dq 0
loc_fn      dq 0
cmd_idx     dd 0
cmd_cyc     dd 1
evt_idx     dd 0
evt_cyc     dd 1
iso_idx     dd 0
iso_cyc     dd 1
ev0         dd 0
ev1         dd 0
ev2         dd 0
ev3         dd 0
x_pci       dd 0
x_slots     dd 0
x_ports     dd 0
x_hcc       dd 0
x_csz       dd 32
x_scratch   dd 0
xcfg_len    dd 0
last_cc     dd 0
dev_count   dd 0
en_route    dd 0
iso_mps     dd 0
iso_burst   dd 0
iso_esit    dd 0
iso_ival    dd 0
iso_dci     dd 0
iso_events  dd 0
hub_status  dd 0
own_hc      db 0
hc_running  db 0
streaming   db 0
en_port     db 0
en_speed    db 0
en_hubslot  db 0
en_hubport  db 0
align 8
hubd        times 16 db 0
cc_counts   times 64 dd 0
port_usb2   times 256 db 0
dev_tab     times MAX_DEVS * DEV_SIZE db 0
