; =============================================================================
;  cam_xhci.inc - a small xHCI (USB 3 host controller) driver for cam.asm
;
;  The firmware's USB driver is detached from the controller (UEFI
;  DisconnectController), the controller is reset and run by this code:
;  command ring, event ring, device slots, control transfers on endpoint 0,
;  root ports and one level of USB 2 hubs, and an isochronous IN ring for
;  the camera. On exit the controller is reset and handed back to the
;  firmware (ConnectController), which enumerates its devices again.
;  Follows the xHCI specification 1.2 (Intel).
; =============================================================================
BS_DISCONNECT   equ 272
PCIIO_LOCATION  equ 112

; operational / runtime registers
X_USBCMD    equ 0x00
X_USBSTS    equ 0x04
X_CRCR      equ 0x18
X_DCBAAP    equ 0x30
X_CONFIG    equ 0x38
X_PORTSC    equ 0x400
X_IMAN      equ 0x20                ; interrupter 0, from the runtime base
X_ERSTSZ    equ 0x28
X_ERSTBA    equ 0x30
X_ERDP      equ 0x38

PS_CCS      equ 1 << 0              ; PORTSC bits
PS_PED      equ 1 << 1
PS_PR       equ 1 << 4
PS_PP       equ 1 << 9
PS_PRC      equ 1 << 21
PS_WPR      equ 1 << 31
PS_KEEP     equ 0x0E00C200          ; bits written back unchanged (PP, PIC, wake)

; TRB types
T_NORMAL    equ 1
T_SETUP     equ 2
T_DATA      equ 3
T_STATUS    equ 4
T_ISOCH     equ 5
T_LINK      equ 6
T_ENABLE_SLOT equ 9
T_ADDRESS   equ 11
T_CONFIG_EP equ 12
T_EVALUATE  equ 13
T_RESET_EP  equ 14
T_SET_DEQ   equ 16
T_EV_XFER   equ 32
T_EV_CMD    equ 33

CMD_TRBS    equ 256                 ; command ring (one page)
EVT_TRBS    equ 1024                ; event ring (four pages)
EP0_TRBS    equ 256
ISO_TRBS    equ 1024                ; isochronous ring (four pages)
MAX_DEVS    equ 16
DEV_SIZE    equ 64                  ; device table entry:
D_SLOT      equ 0                   ;  slot id (byte)
D_PORT      equ 1                   ;  root port (byte)
D_SPEED     equ 2                   ;  speed (byte)
D_HUBSLOT   equ 3                   ;  parent hub slot (byte), 0 = root
D_HUBPORT   equ 4                   ;  port on that hub (byte)
D_CLASS     equ 5                   ;  device class (byte)
D_ISCAM     equ 6                   ;  1 = video interface found
D_MPS0      equ 8                   ;  endpoint 0 max packet (word)
D_VID       equ 10                  ;  (word)
D_PID       equ 12                  ;  (word)
D_ROUTE     equ 16                  ;  route string (dword)
D_RING      equ 24                  ;  endpoint 0 ring: base (qword),
D_RIDX      equ 32                  ;   enqueue index (dword),
D_RCYC      equ 36                  ;   cycle (dword)
D_OUTCTX    equ 40                  ;  output device context (qword)

; -----------------------------------------------------------------------------
;  Finding the controller and taking it over
; -----------------------------------------------------------------------------
; The xHCI controller whose firmware handle we can find -> CF=1 if none
xhci_find:
    push rbx
    xor ebx, ebx                    ; bus/device/function
.l:
    mov eax, ebx
    shl eax, 8
    or eax, 0x80000008              ; class code register
    mov dx, 0xCF8
    out dx, eax
    mov dx, 0xCFC
    in eax, dx
    shr eax, 8
    cmp eax, 0x0C0330               ; USB, xHCI
    jne .next
    mov eax, ebx
    shl eax, 8
    mov [x_pci], eax
    call find_pci_handle
    jnc .found
.next:
    inc ebx
    cmp ebx, 16 * 256               ; buses 0-15
    jb .l
    pop rbx
    stc
    ret
.found:
    pop rbx
    clc
    ret

; PCI I/O handle at the location in x_pci -> x_handle, CF=1 if none
find_pci_handle:
    push rbx
    push r12
    mov ecx, 2                      ; ByProtocol
    lea rdx, [pciio_guid]
    xor r8d, r8d
    lea r9, [hcount]
    lea rax, [hbuf]
    mov [xargs], rax
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi_call
    test rax, rax
    jnz .none
    xor r12d, r12d
.l:
    cmp r12, [hcount]
    jae .free_none
    mov rbx, [hbuf]
    mov rcx, [rbx + r12 * 8]
    mov [x_handle], rcx
    lea rdx, [pciio_guid]
    lea r8, [io_tmp]
    mov rax, [bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi_call
    test rax, rax
    jnz .next
    mov rcx, [io_tmp]               ; GetLocation(seg, bus, dev, fn)
    lea rdx, [loc_seg]
    lea r8, [loc_bus]
    lea r9, [loc_dev]
    lea rax, [loc_fn]
    mov [xargs], rax
    mov rax, [rcx + PCIIO_LOCATION]
    call efi_call
    test rax, rax
    jnz .next
    mov eax, [loc_bus]
    shl eax, 5
    or eax, [loc_dev]
    shl eax, 3
    or eax, [loc_fn]
    shl eax, 8
    cmp eax, [x_pci]
    je .free_found
.next:
    inc r12
    jmp .l
.free_found:
    call .free
    pop r12
    pop rbx
    clc
    ret
.free_none:
    call .free
.none:
    pop r12
    pop rbx
    stc
    ret
.free:
    mov rcx, [hbuf]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    jmp efi_call

xcfg_rd:                        ; EDX = config offset -> EAX
    mov eax, [x_pci]
    or eax, edx
    or eax, 0x80000000
    push rdx
    mov dx, 0xCF8
    out dx, eax
    mov dx, 0xCFC
    in eax, dx
    pop rdx
    ret

xcfg_wr:                        ; EDX = offset, EAX = value
    push rax
    mov eax, [x_pci]
    or eax, edx
    or eax, 0x80000000
    push rdx
    mov dx, 0xCF8
    out dx, eax
    pop rdx
    pop rax
    push rdx
    mov dx, 0xCFC
    out dx, eax
    pop rdx
    ret

; Detach the firmware, reset and start the controller. CF=1 on failure.
xhci_take:
    mov rcx, [x_handle]             ; firmware drivers off this controller
    xor edx, edx
    xor r8d, r8d
    mov rax, [bs]
    mov rax, [rax + BS_DISCONNECT]
    call efi_call
    mov [x_disc_status], rax
    mov byte [own_hc], 1
    mov edx, 0x04                   ; memory, bus master, interrupts off
    call xcfg_rd
    movzx eax, ax
    or eax, 0x406
    call xcfg_wr
    mov edx, 0x10                   ; registers (64-bit BAR)
    call xcfg_rd
    mov ecx, eax
    and eax, 0xFFFFFFF0
    mov [x_base], rax
    and ecx, 6
    cmp ecx, 4
    jne .bar32
    mov edx, 0x14
    call xcfg_rd
    mov [x_base + 4], eax
.bar32:
    mov rbx, [x_base]
    movzx eax, byte [rbx]           ; capability registers
    add rax, rbx
    mov [x_op], rax
    mov eax, [rbx + 0x18]
    and eax, ~0x1F
    add rax, rbx
    mov [x_rt], rax
    mov eax, [rbx + 0x14]
    and eax, ~3
    add rax, rbx
    mov [x_db], rax
    mov eax, [rbx + 4]              ; HCSPARAMS1
    movzx ecx, al
    cmp ecx, 32
    jbe .slots
    mov ecx, 32
.slots:
    mov [x_slots], ecx
    shr eax, 24
    mov [x_ports], eax
    mov eax, [rbx + 0x10]           ; HCCPARAMS1
    mov [x_hcc], eax
    mov dword [x_csz], 32           ; context size
    test eax, 4
    jz .csz
    mov dword [x_csz], 64
.csz:
    call xhci_handoff
    call xhci_protocols
    ; ---- halt, reset ----
    mov rbx, [x_op]
    and dword [rbx + X_USBCMD], ~1
    lea rdx, [rbx + X_USBSTS]
    mov ecx, 1
    mov r8d, 1                      ; halted
    mov r9d, 100
    call xwait
    mov dword [rbx + X_USBCMD], 2   ; HCRST
    DELAY_MS 2
    lea rdx, [rbx + X_USBCMD]
    mov ecx, 2
    xor r8d, r8d
    mov r9d, 1000
    call xwait
    jc .fail
    lea rdx, [rbx + X_USBSTS]
    mov ecx, 1 << 11                ; controller not ready
    xor r8d, r8d
    mov r9d, 1000
    call xwait
    jc .fail
    ; ---- memory structures ----
    mov eax, [x_slots]
    mov [rbx + X_CONFIG], eax
    mov rdi, 4096                   ; device context base address array
    api ALLOC_DMA
    test rax, rax
    jz .fail
    mov [x_dcbaa], rax
    call zero_page
    mov rcx, [x_base]               ; scratchpad buffers the controller wants
    mov eax, [rcx + 8]
    mov ecx, eax
    shr eax, 27
    and eax, 0x1F
    shr ecx, 21
    and ecx, 0x1F
    shl ecx, 5
    or eax, ecx
    mov [x_scratch], eax
    test eax, eax
    jz .no_scratch
    mov rdi, 4096
    api ALLOC_DMA
    test rax, rax
    jz .fail
    mov r12, rax
    call zero_page
    mov edi, [x_scratch]
    shl rdi, 12
    api ALLOC_DMA
    test rax, rax
    jz .fail
    xor ecx, ecx
.sp:
    mov [r12 + rcx * 8], rax
    add rax, 4096
    inc ecx
    cmp ecx, [x_scratch]
    jb .sp
    mov rax, [x_dcbaa]
    mov [rax], r12
.no_scratch:
    mov rax, [x_dcbaa]
    mov [rbx + X_DCBAAP], eax
    shr rax, 32
    mov [rbx + X_DCBAAP + 4], eax
    mov rdi, CMD_TRBS * 16          ; command ring
    api ALLOC_DMA
    test rax, rax
    jz .fail
    mov [cmd_ring], rax
    call zero_page
    mov dword [cmd_idx], 0
    mov dword [cmd_cyc], 1
    or rax, 1                       ; ring cycle state 1
    mov [rbx + X_CRCR], eax
    shr rax, 32
    mov [rbx + X_CRCR + 4], eax
    mov rdi, EVT_TRBS * 16          ; event ring and its segment table
    api ALLOC_DMA
    test rax, rax
    jz .fail
    mov [evt_ring], rax
    mov rdi, rax
    xor eax, eax
    mov ecx, EVT_TRBS * 4
    rep stosd
    mov dword [evt_idx], 0
    mov dword [evt_cyc], 1
    mov rdi, 4096
    api ALLOC_DMA
    test rax, rax
    jz .fail
    mov [evt_erst], rax
    call zero_page
    mov rcx, [evt_ring]
    mov [rax], rcx
    mov dword [rax + 8], EVT_TRBS
    mov rdx, [x_rt]
    mov dword [rdx + X_ERSTSZ], 1
    mov rcx, [evt_ring]
    mov [rdx + X_ERDP], ecx
    shr rcx, 32
    mov [rdx + X_ERDP + 4], ecx
    mov [rdx + X_ERSTBA], eax
    shr rax, 32
    mov [rdx + X_ERSTBA + 4], eax
    mov rdi, 4096                   ; input context, control data
    api ALLOC_DMA
    test rax, rax
    jz .fail
    mov [x_input], rax
    mov rdi, 4096
    api ALLOC_DMA
    test rax, rax
    jz .fail
    mov [x_data], rax
    ; ---- run ----
    mov dword [rbx + X_USBCMD], 1
    lea rdx, [rbx + X_USBSTS]
    mov ecx, 1
    xor r8d, r8d
    mov r9d, 100
    call xwait
    jc .fail
    mov byte [hc_running], 1
    test dword [x_hcc], 8           ; port power control: power them
    jz .powered
    mov ecx, 1
.pp:
    call portsc_addr
    mov eax, [rdx]
    and eax, PS_KEEP
    or eax, PS_PP
    mov [rdx], eax
    inc ecx
    cmp ecx, [x_ports]
    jbe .pp
.powered:
    DELAY_MS 200                    ; let devices connect
    clc
    ret
.fail:
    stc
    ret

zero_page:                      ; RAX = page
    push rax
    push rcx
    push rdi
    mov rdi, rax
    xor eax, eax
    mov ecx, 1024
    rep stosd
    pop rdi
    pop rcx
    pop rax
    ret

; BIOS -> OS ownership (USB legacy support capability)
xhci_handoff:
    mov rbx, [x_base]
    mov eax, [x_hcc]
    shr eax, 16
    shl eax, 2
    jz .ret
    add rbx, rax
.cap:
    mov eax, [rbx]
    cmp al, 1
    je .legacy
    movzx eax, ah
    test eax, eax
    jz .ret
    lea rbx, [rbx + rax * 4]
    jmp .cap
.legacy:
    or dword [rbx], 1 << 24         ; OS owned
    lea rdx, [rbx]
    mov ecx, 1 << 16                ; wait for BIOS owned to clear
    xor r8d, r8d
    mov r9d, 1000
    call xwait
    mov dword [rbx + 4], 0xE0000000 ; SMIs off, status cleared
.ret:
    ret

; Which root ports are USB 2 (supported protocol capabilities)
xhci_protocols:
    lea rdi, [port_usb2]
    xor eax, eax
    mov ecx, 256 / 4
    rep stosd
    mov rbx, [x_base]
    mov eax, [x_hcc]
    shr eax, 16
    shl eax, 2
    jz .ret
    add rbx, rax
.cap:
    mov eax, [rbx]
    cmp al, 2
    jne .next
    shr eax, 24                     ; major revision
    cmp eax, 2
    jne .next
    mov eax, [rbx + 8]
    movzx ecx, al                   ; first port
    movzx edx, ah                   ; count
.mark:
    test edx, edx
    jz .next
    cmp ecx, 255
    ja .next
    lea rdi, [port_usb2]
    mov byte [rdi + rcx], 1
    inc ecx
    dec edx
    jmp .mark
.next:
    mov eax, [rbx]
    movzx eax, ah
    test eax, eax
    jz .ret
    lea rbx, [rbx + rax * 4]
    jmp .cap
.ret:
    ret

portsc_addr:                    ; ECX = port (1..) -> RDX
    mov rdx, rcx
    dec rdx
    shl rdx, 4
    add rdx, [x_op]
    add rdx, X_PORTSC
    ret

; Wait until ([RDX] & ECX) == R8D, up to R9D ms. CF=1 on timeout.
xwait:
    push rax
.l:
    mov eax, [rdx]
    and eax, ecx
    cmp eax, r8d
    je .ok
    test r9d, r9d
    jz .timeout
    dec r9d
    DELAY_MS 1
    jmp .l
.ok:
    pop rax
    clc
    ret
.timeout:
    pop rax
    stc
    ret

; Give the controller back to the firmware
xhci_release:
    cmp byte [own_hc], 0
    je .ret
    mov rbx, [x_op]
    test rbx, rbx
    jz .connect
    and dword [rbx + X_USBCMD], ~1  ; stop, reset: no more DMA into our memory
    lea rdx, [rbx + X_USBSTS]
    mov ecx, 1
    mov r8d, 1
    mov r9d, 100
    call xwait
    mov dword [rbx + X_USBCMD], 2
    DELAY_MS 10
    lea rdx, [rbx + X_USBCMD]
    mov ecx, 2
    xor r8d, r8d
    mov r9d, 1000
    call xwait
.connect:
    mov rcx, [x_handle]
    xor edx, edx
    xor r8d, r8d
    mov r9d, 1                      ; recursive: hubs, the stick, ...
    mov rax, [bs]
    mov rax, [rax + BS_CONNECT]
    call efi_call
    mov byte [own_hc], 0
    mov byte [hc_running], 0
.ret:
    ret

; -----------------------------------------------------------------------------
;  Rings
; -----------------------------------------------------------------------------
; Put a TRB on a ring. RBX = ring base, R12 -> index (dword) then cycle
; (dword), R13D = ring size; EAX/ECX/EDX/R8D = the four dwords (cycle bit
; of the last is set here). Returns RAX = address of the TRB written.
ring_put:
    push rsi
    push rdi
    mov edi, [r12]                  ; index
    shl rdi, 4
    add rdi, rbx
    mov [rdi], eax
    mov [rdi + 4], ecx
    mov [rdi + 8], edx
    and r8d, ~1
    or r8d, [r12 + 4]               ; cycle
    mov [rdi + 12], r8d
    mov rsi, rdi                    ; (returned)
    inc dword [r12]
    mov eax, [r12]
    lea ecx, [r13d - 1]
    cmp eax, ecx
    jb .done
    mov rdi, rbx                    ; last slot: link back, toggle cycle
    shl rcx, 4
    add rcx, rbx
    mov [rcx], edi
    shr rdi, 32
    mov [rcx + 4], edi
    mov dword [rcx + 8], 0
    mov eax, (T_LINK << 10) | 2     ; toggle cycle
    or eax, [r12 + 4]
    mov [rcx + 12], eax
    xor dword [r12 + 4], 1
    mov dword [r12], 0
.done:
    mov rax, rsi
    pop rdi
    pop rsi
    ret

doorbell:                       ; ECX = slot (0 = commands), EAX = target
    push rdx
    mov rdx, [x_db]
    mov [rdx + rcx * 4], eax
    pop rdx
    ret

; Next event -> ev0..ev3, ZF=0 if there was one (non-blocking)
evt_next:
    push rax
    push rcx
    push rsi
    mov esi, [evt_idx]
    shl rsi, 4
    add rsi, [evt_ring]
    mov eax, [rsi + 12]
    and eax, 1
    cmp eax, [evt_cyc]
    jne .none
    mov eax, [rsi]
    mov [ev0], eax
    mov eax, [rsi + 4]
    mov [ev1], eax
    mov eax, [rsi + 8]
    mov [ev2], eax
    mov eax, [rsi + 12]
    mov [ev3], eax
    mov eax, [evt_idx]              ; advance, tell the controller
    inc eax
    cmp eax, EVT_TRBS
    jb .idx
    xor eax, eax
    xor dword [evt_cyc], 1
.idx:
    mov [evt_idx], eax
    shl rax, 4
    add rax, [evt_ring]
    or rax, 8                       ; clear "event handler busy"
    mov rcx, [x_rt]
    mov [rcx + X_ERDP], eax
    shr rax, 32
    mov [rcx + X_ERDP + 4], eax
    or eax, 1                       ; ZF=0
    pop rsi
    pop rcx
    pop rax
    ret
.none:
    xor eax, eax                    ; ZF=1
    pop rsi
    pop rcx
    pop rax
    ret

; Wait up to R9D ms for an event of type EAX (others are handed to
; iso_event when streaming). CF=1 on timeout; ev0..ev3 hold it.
evt_wait:
    push rbx
    mov ebx, eax
.l:
    call evt_next
    jz .idle
    mov eax, [ev3]
    shr eax, 10
    and eax, 63
    cmp eax, ebx
    je .got
    cmp eax, T_EV_XFER
    jne .l
    cmp byte [streaming], 0
    je .l
    call iso_event
    jmp .l
.idle:
    test r9d, r9d
    jz .timeout
    dec r9d
    DELAY_MS 1
    jmp .l
.got:
    pop rbx
    clc
    ret
.timeout:
    pop rbx
    stc
    ret

; Run a command: EAX/ECX/EDX/R8D = TRB. -> EAX = completion code,
; EDX = slot id. CF=1 unless the code is 1 (success).
command:
    push rbx
    push r12
    push r13
    mov rbx, [cmd_ring]
    lea r12, [cmd_idx]
    mov r13d, CMD_TRBS
    call ring_put
    xor ecx, ecx
    xor eax, eax
    call doorbell
    mov eax, T_EV_CMD
    mov r9d, 2000
    call evt_wait
    jc .timeout
    mov eax, [ev2]
    shr eax, 24
    mov edx, [ev3]
    shr edx, 24
    mov [last_cc], eax
    cmp eax, 1
    je .ok
    stc
    jmp .ret
.timeout:
    mov dword [last_cc], 0xFF
    mov eax, 0xFF
    stc
    jmp .ret
.ok:
    clc
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
;  Control transfers on endpoint 0
; -----------------------------------------------------------------------------
; RBP = device entry, RDI = setup packet (8 bytes), RSI = data (copied
; through x_data), ECX = length, EDX = direction (USB_IN/OUT/NODATA).
; CF=1 on failure (last_cc = completion code).
xcontrol:
    push rbx
    push r12
    push r13
    push r14
    push rsi
    push rcx
    mov r14d, edx
    cmp edx, USB_OUT                ; outgoing data: into the DMA page
    jne .setup
    push rdi
    mov rdi, [x_data]
    rep movsb
    pop rdi
.setup:
    mov rbx, [rbp + D_RING]
    lea r12, [rbp + D_RIDX]
    mov r13d, EP0_TRBS
    mov eax, [rdi]
    mov ecx, [rdi + 4]
    mov edx, 8
    mov r8d, (T_SETUP << 10) | (1 << 6)     ; immediate data
    cmp r14d, USB_IN
    jne .trt_out
    or r8d, 3 << 16                 ; transfer type: IN data
    jmp .put_setup
.trt_out:
    cmp r14d, USB_OUT
    jne .put_setup
    or r8d, 2 << 16                 ; OUT data
.put_setup:
    call ring_put
    cmp r14d, USB_NODATA
    je .status
    mov rax, [x_data]               ; data stage
    mov rcx, rax
    shr rcx, 32
    mov edx, [rsp]                  ; length
    mov r8d, T_DATA << 10
    cmp r14d, USB_IN
    jne .put_data
    or r8d, 1 << 16
.put_data:
    call ring_put
.status:
    xor eax, eax
    xor ecx, ecx
    xor edx, edx
    mov r8d, (T_STATUS << 10) | (1 << 5)    ; interrupt on completion
    cmp r14d, USB_IN
    je .put_status
    or r8d, 1 << 16                 ; status stage is IN unless data was IN
.put_status:
    call ring_put
    movzx ecx, byte [rbp + D_SLOT]
    mov eax, 1                      ; endpoint 0
    call doorbell
.wait:
    mov eax, T_EV_XFER
    mov r9d, 1500
    call evt_wait
    jc .timeout
    mov eax, [ev3]                  ; for this device's endpoint 0?
    shr eax, 24
    cmp al, [rbp + D_SLOT]
    jne .wait
    mov eax, [ev3]
    shr eax, 16
    and eax, 31
    cmp eax, 1
    jne .wait
    mov eax, [ev2]
    shr eax, 24
    mov [last_cc], eax
    cmp eax, 1
    je .done
    cmp eax, 13                     ; short packet
    je .done
    call ep0_recover                ; stalled: reset the endpoint
    jmp .fail
.timeout:
    mov dword [last_cc], 0xFF
.fail:
    pop rcx
    pop rsi
    stc
    jmp .ret
.done:
    pop rcx
    pop rsi
    cmp r14d, USB_IN                ; incoming data: out of the DMA page
    jne .ok
    push rsi
    push rdi
    push rcx
    mov rdi, rsi
    mov rsi, [x_data]
    rep movsb
    pop rcx
    pop rdi
    pop rsi
.ok:
    clc
.ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; After a stall on endpoint 0: Reset Endpoint, then move its dequeue
; pointer to our enqueue position
ep0_recover:
    push qword [last_cc]
    movzx edx, byte [rbp + D_SLOT]
    shl edx, 24
    or edx, (1 << 16) | (T_RESET_EP << 10)
    mov r8d, edx
    xor eax, eax
    xor ecx, ecx
    xor edx, edx
    call command
    mov eax, [rbp + D_RIDX]
    shl rax, 4
    add rax, [rbp + D_RING]
    or eax, [rbp + D_RCYC]
    mov rcx, rax
    shr rcx, 32
    xor edx, edx
    movzx r8d, byte [rbp + D_SLOT]
    shl r8d, 24
    or r8d, (1 << 16) | (T_SET_DEQ << 10)
    call command
    pop rax
    mov [last_cc], eax
    ret

; -----------------------------------------------------------------------------
;  Enumeration
; -----------------------------------------------------------------------------
xhci_enumerate:
    mov dword [dev_count], 0
    mov ecx, 1
.port:
    push rcx
    call portsc_addr
    mov eax, [rdx]
    test eax, PS_CCS
    jz .next
    lea rax, [port_usb2]
    cmp byte [rax + rcx], 0
    je .usb3
    mov eax, [rdx]                  ; USB 2: reset the port to enable it
    and eax, PS_KEEP
    or eax, PS_PR
    mov [rdx], eax
    push rcx
    mov ecx, PS_PRC
    mov r8d, PS_PRC
    mov r9d, 200
    call xwait
    pop rcx
    mov eax, [rdx]                  ; clear the change bit
    and eax, PS_KEEP
    or eax, PS_PRC
    mov [rdx], eax
    DELAY_MS 20
    jmp .enabled
.usb3:
    push rcx                        ; USB 3 links enable by themselves
    mov ecx, PS_PED
    mov r8d, PS_PED
    mov r9d, 300
    call xwait
    pop rcx
.enabled:
    mov eax, [rdx]
    test eax, PS_PED
    jz .next
    shr eax, 10
    and eax, 15                     ; speed
    mov [en_speed], al
    mov [en_port], cl
    mov dword [en_route], 0
    mov byte [en_hubslot], 0
    mov byte [en_hubport], 0
    call enumerate_device
.next:
    pop rcx
    inc ecx
    cmp ecx, [x_ports]
    jbe .port
    ret

; New device at en_port/en_route/en_speed (en_hubslot/hubport if behind a
; hub): slot, address, descriptors. RBP -> its table entry. CF=1 if failed.
enumerate_device:
    mov eax, [dev_count]
    cmp eax, MAX_DEVS
    jae .fail
    imul eax, eax, DEV_SIZE
    lea rbp, [dev_tab]
    add rbp, rax
    mov rdi, rbp
    xor eax, eax
    mov ecx, DEV_SIZE / 4
    rep stosd
    mov al, [en_port]
    mov [rbp + D_PORT], al
    mov al, [en_speed]
    mov [rbp + D_SPEED], al
    mov al, [en_hubslot]
    mov [rbp + D_HUBSLOT], al
    mov al, [en_hubport]
    mov [rbp + D_HUBPORT], al
    mov eax, [en_route]
    mov [rbp + D_ROUTE], eax
    xor eax, eax                    ; Enable Slot
    xor ecx, ecx
    xor edx, edx
    mov r8d, T_ENABLE_SLOT << 10
    call command
    jc .fail
    mov [rbp + D_SLOT], dl
    inc dword [dev_count]
    mov rdi, 4096                   ; output context, endpoint 0 ring
    api ALLOC_DMA
    test rax, rax
    jz .fail
    call zero_page
    mov [rbp + D_OUTCTX], rax
    movzx ecx, byte [rbp + D_SLOT]
    mov rdx, [x_dcbaa]
    mov [rdx + rcx * 8], rax
    mov rdi, 4096
    api ALLOC_DMA
    test rax, rax
    jz .fail
    call zero_page
    mov [rbp + D_RING], rax
    mov dword [rbp + D_RIDX], 0
    mov dword [rbp + D_RCYC], 1
    mov word [rbp + D_MPS0], 8      ; endpoint 0 packet size by speed
    movzx eax, byte [rbp + D_SPEED]
    cmp eax, 3
    jne .not_hs
    mov word [rbp + D_MPS0], 64
.not_hs:
    cmp eax, 4
    jb .mps
    mov word [rbp + D_MPS0], 512
.mps:
    ; ---- input context: slot and endpoint 0 ----
    mov rax, [x_input]
    call zero_page
    mov dword [rax + 4], 3          ; add slot, endpoint 0
    mov rdi, rax
    add edi, [x_csz]                ; slot context
    movzx ecx, byte [rbp + D_SPEED]
    shl ecx, 20
    or ecx, [rbp + D_ROUTE]
    or ecx, 1 << 27                 ; one context entry
    mov [rdi], ecx
    movzx ecx, byte [rbp + D_PORT]
    shl ecx, 16
    mov [rdi + 4], ecx
    movzx ecx, byte [rbp + D_HUBSLOT]   ; full/low speed behind a USB 2
    test ecx, ecx                       ; hub: its transaction translator
    jz .ep0
    cmp byte [rbp + D_SPEED], 3
    jae .ep0
    movzx edx, byte [rbp + D_HUBPORT]
    shl edx, 8
    or ecx, edx
    mov [rdi + 8], ecx
.ep0:
    add edi, [x_csz]                ; endpoint 0 context
    movzx ecx, word [rbp + D_MPS0]
    shl ecx, 16
    or ecx, (4 << 3) | (3 << 1)     ; control, 3 error retries
    mov [rdi + 4], ecx
    mov rcx, [rbp + D_RING]
    or rcx, 1                       ; dequeue cycle state
    mov [rdi + 8], ecx
    shr rcx, 32
    mov [rdi + 12], ecx
    mov dword [rdi + 16], 8         ; average TRB length
    mov rax, [x_input]              ; Address Device
    mov rcx, rax
    shr rcx, 32
    xor edx, edx
    movzx r8d, byte [rbp + D_SLOT]
    shl r8d, 24
    or r8d, T_ADDRESS << 10
    call command
    jc .fail
    DELAY_MS 10
    ; ---- device descriptor ----
    mov dword [setup], 0x01000680   ; GET_DESCRIPTOR(device), 8 bytes
    mov dword [setup + 4], 8 << 16
    lea rdi, [setup]
    lea rsi, [devd]
    mov ecx, 8
    mov edx, USB_IN
    call xcontrol
    jc .fail
    movzx eax, byte [devd + 7]      ; real endpoint 0 size (full speed)
    cmp ax, [rbp + D_MPS0]
    je .full_desc
    cmp byte [rbp + D_SPEED], 3
    jae .full_desc
    mov [rbp + D_MPS0], ax
    call update_ep0
.full_desc:
    mov word [setup + 6], 18
    lea rdi, [setup]
    lea rsi, [devd]
    mov ecx, 18
    mov edx, USB_IN
    call xcontrol
    jc .fail
    mov ax, [devd + 8]
    mov [rbp + D_VID], ax
    mov ax, [devd + 10]
    mov [rbp + D_PID], ax
    mov al, [devd + 4]
    mov [rbp + D_CLASS], al
    ; ---- configuration: is it a camera? ----
    call get_config
    jc .fail
    call has_video
    jne .not_cam
    mov byte [rbp + D_ISCAM], 1
    cmp qword [cam_dev], 0
    jne .not_cam
    mov [cam_dev], rbp
    mov ax, [rbp + D_VID]
    mov [cam_vid], ax
    mov ax, [rbp + D_PID]
    mov [cam_pid], ax
    lea rsi, [xcfg_buf]             ; keep its configuration for the parser
    lea rdi, [cfg_buf]
    mov ecx, [xcfg_len]
    mov [cfg_len], ecx
    rep movsb
.not_cam:
    cmp byte [rbp + D_CLASS], 9     ; a hub (first tier only)
    jne .ok
    cmp byte [rbp + D_HUBSLOT], 0
    jne .ok
    cmp byte [rbp + D_SPEED], 3
    ja .ok                          ; (USB 3 hubs: their USB 2 half is
    call hub_enumerate              ;  enumerated on a USB 2 port)
.ok:
    clc
    ret
.fail:
    stc
    ret

; Endpoint 0 packet size changed: Evaluate Context
update_ep0:
    mov rax, [x_input]
    call zero_page
    mov dword [rax + 4], 2          ; endpoint 0
    mov rdi, rax
    add edi, [x_csz]
    add edi, [x_csz]
    movzx ecx, word [rbp + D_MPS0]
    shl ecx, 16
    or ecx, (4 << 3) | (3 << 1)
    mov [rdi + 4], ecx
    mov rcx, [x_input]
    mov rax, rcx
    shr rcx, 32
    xor edx, edx
    movzx r8d, byte [rbp + D_SLOT]
    shl r8d, 24
    or r8d, T_EVALUATE << 10
    jmp command

; Whole configuration descriptor of device RBP -> xcfg_buf / xcfg_len
get_config:
    mov dword [setup], 0x02000680
    mov dword [setup + 4], 9 << 16
    lea rdi, [setup]
    lea rsi, [xcfg_buf]
    mov ecx, 9
    mov edx, USB_IN
    call xcontrol
    jc .ret
    movzx ecx, word [xcfg_buf + 2]
    cmp ecx, CFG_MAX
    jbe .len
    mov ecx, CFG_MAX
.len:
    mov [xcfg_len], ecx
    mov [setup + 6], cx
    lea rdi, [setup]
    lea rsi, [xcfg_buf]
    mov edx, USB_IN
    call xcontrol
.ret:
    ret

has_video:                      ; ZF=1 if xcfg_buf has a video interface
    push rbx
    push rcx
    lea rbx, [xcfg_buf]
    mov ecx, [xcfg_len]
    add rcx, rbx
.l:
    lea rax, [rbx + 2]
    cmp rax, rcx
    ja .no
    movzx eax, byte [rbx]
    cmp eax, 2
    jb .no
    cmp byte [rbx + 1], 4
    jne .next
    cmp byte [rbx + 5], 0x0E
    je .yes
.next:
    add rbx, rax
    jmp .l
.no:
    or ecx, 1                       ; ZF=0
.yes:
    pop rcx
    pop rbx
    ret

set_configuration:              ; RBP = device, value from xcfg_buf
    mov al, [xcfg_buf + 5]
set_config_al:                  ; ... or the value in AL
    mov byte [setup], 0
    mov byte [setup + 1], 9
    movzx eax, al
    mov [setup + 2], ax
    mov dword [setup + 4], 0
    lea rdi, [setup]
    xor esi, esi
    xor ecx, ecx
    mov edx, USB_NODATA
    jmp xcontrol

; A USB 2 hub: configure it, power and reset its ports, enumerate devices
hub_enumerate:
    push rbp
    push r12
    push r13
    call set_configuration
    jc .ret
    mov dword [setup], 0x290006A0   ; GET_DESCRIPTOR(hub)
    mov dword [setup + 4], 9 << 16
    lea rdi, [setup]
    lea rsi, [hubd]
    mov ecx, 9
    mov edx, USB_IN
    call xcontrol
    jc .ret
    movzx r12d, byte [hubd + 2]     ; ports
    cmp r12d, 15
    jbe .np
    mov r12d, 15
.np:
    ; tell the controller this slot is a hub (Configure Endpoint, slot only)
    mov rax, [x_input]
    call zero_page
    mov dword [rax + 4], 1
    mov rdi, rax
    add edi, [x_csz]
    mov rsi, [rbp + D_OUTCTX]
    mov ecx, [rsi]
    or ecx, 1 << 26                 ; hub
    mov [rdi], ecx
    mov ecx, [rsi + 4]
    and ecx, 0x00FFFFFF
    mov edx, r12d
    shl edx, 24
    or ecx, edx                     ; number of ports
    mov [rdi + 4], ecx
    mov ecx, [rsi + 8]
    mov [rdi + 8], ecx
    mov rax, [x_input]
    mov rcx, rax
    shr rcx, 32
    xor edx, edx
    movzx r8d, byte [rbp + D_SLOT]
    shl r8d, 24
    or r8d, T_CONFIG_EP << 10
    call command
    mov r13d, 1                     ; power every port
.power:
    mov dword [setup], 0x00080323   ; SET_FEATURE(PORT_POWER)
    mov [setup + 4], r13d
    lea rdi, [setup]
    xor esi, esi
    xor ecx, ecx
    mov edx, USB_NODATA
    call xcontrol
    inc r13d
    cmp r13d, r12d
    jbe .power
    movzx eax, byte [hubd + 5]      ; power-on to power-good, 2 ms units
    lea rdi, [rax * 2 + 100]
    api SLEEP
    mov r13d, 1
.port:
    call hub_port_status
    jc .next
    test byte [hub_status], 1       ; connected
    jz .next
    mov dword [setup], 0x00040323   ; SET_FEATURE(PORT_RESET)
    mov [setup + 4], r13d
    lea rdi, [setup]
    xor esi, esi
    xor ecx, ecx
    mov edx, USB_NODATA
    call xcontrol
    mov ebx, 20
.reset_wait:
    DELAY_MS 10
    call hub_port_status
    test byte [hub_status + 2], 0x10    ; reset change
    jnz .reset_done
    dec ebx
    jnz .reset_wait
    jmp .next
.reset_done:
    mov dword [setup], 0x00140123   ; CLEAR_FEATURE(C_PORT_RESET)
    mov [setup + 4], r13d
    lea rdi, [setup]
    xor esi, esi
    xor ecx, ecx
    mov edx, USB_NODATA
    call xcontrol
    DELAY_MS 20
    test byte [hub_status], 2       ; enabled
    jz .next
    mov byte [en_speed], 1          ; full
    test byte [hub_status + 1], 2   ; low speed
    jz .hs
    mov byte [en_speed], 2
.hs:
    test byte [hub_status + 1], 4   ; high speed
    jz .route
    mov byte [en_speed], 3
.route:
    mov al, [rbp + D_PORT]
    mov [en_port], al
    mov [en_route], r13d            ; tier 1: the hub port number
    mov al, [rbp + D_SLOT]
    mov [en_hubslot], al
    mov [en_hubport], r13b
    push rbp
    call enumerate_device
    pop rbp
.next:
    inc r13d
    cmp r13d, r12d
    jbe .port
.ret:
    pop r13
    pop r12
    pop rbp
    ret

hub_port_status:                ; R13D = port -> hub_status (4 bytes)
    mov dword [setup], 0x000000A3   ; GET_STATUS(port)
    mov [setup + 4], r13d
    mov word [setup + 6], 4
    lea rdi, [setup]
    lea rsi, [hub_status]
    mov ecx, 4
    mov edx, USB_IN
    jmp xcontrol

; List what was found
xhci_list:
    push rbx
    push r12
    lea rsi, [s_x_devs]
    call ps
    mov eax, [dev_count]
    call pdec
    call pnl
    xor r12d, r12d
.l:
    cmp r12d, [dev_count]
    jae .done
    imul eax, r12d, DEV_SIZE
    lea rbx, [dev_tab]
    add rbx, rax
    lea rsi, [s_x_port]
    call ps
    movzx eax, byte [rbx + D_PORT]
    call pdec
    cmp byte [rbx + D_HUBSLOT], 0
    je .speed
    lea rsi, [s_x_via]
    call ps
    movzx eax, byte [rbx + D_HUBPORT]
    call pdec
.speed:
    movzx eax, byte [rbx + D_SPEED]
    and eax, 7
    lea rsi, [speed_names]
    shl eax, 4
    add rsi, rax
    call ps
    movzx eax, word [rbx + D_VID]
    mov ecx, 4
    call phex
    mov rdi, ':'
    api PUTC
    movzx eax, word [rbx + D_PID]
    mov ecx, 4
    call phex
    lea rsi, [s_class]
    call ps
    movzx eax, byte [rbx + D_CLASS]
    mov ecx, 2
    call phex
    movzx eax, byte [rbx + D_CLASS]
    call class_name
    call ps
    cmp byte [rbx + D_ISCAM], 0
    je .eol
    lea rsi, [s_x_cam]
    call ps
.eol:
    call pnl
    inc r12d
    jmp .l
.done:
    pop r12
    pop rbx
    ret

; -----------------------------------------------------------------------------
;  Isochronous streaming
; -----------------------------------------------------------------------------
; Add the chosen isochronous IN endpoint (sel_ep / alt sel_alt) to the
; camera's slot: Configure Endpoint. CF=1 on failure.
iso_configure:
    mov rbp, [cam_dev]
    call find_ep_desc               ; RSI -> endpoint descriptor
    jc .fail
    movzx eax, word [rsi + 4]       ; packet size, extra transactions
    mov ecx, eax
    and eax, 0x7FF
    mov [iso_mps], eax
    shr ecx, 11
    and ecx, 3
    mov [iso_burst], ecx
    lea edx, [ecx + 1]
    imul eax, edx
    mov [iso_esit], eax
    movzx eax, byte [rsi + 6]       ; interval: 2^(bInterval-1) units
    dec eax                         ;  (full speed: frames -> +3)
    cmp byte [rbp + D_SPEED], 1
    jne .ival
    add eax, 3
.ival:
    mov [iso_ival], eax
    movzx eax, byte [sel_ep]        ; device context index
    mov ecx, eax
    and ecx, 15
    shl ecx, 1
    test al, 0x80
    jz .dci
    inc ecx
.dci:
    mov [iso_dci], ecx
    mov rdi, ISO_TRBS * 16          ; ring and buffers (one page each,
    api ALLOC_DMA                   ;  so none crosses 64 KB)
    test rax, rax
    jz .fail
    mov [iso_ring], rax
    mov rdi, rax
    xor eax, eax
    mov ecx, ISO_TRBS * 4
    rep stosd
    mov dword [iso_idx], 0
    mov dword [iso_cyc], 1
    mov edi, (ISO_TRBS - 1) * 4096
    api ALLOC_DMA
    test rax, rax
    jz .fail
    mov [iso_bufs], rax
    ; ---- input context ----
    mov rax, [x_input]
    call zero_page
    mov ecx, 1
    mov edx, [iso_dci]
    bts ecx, edx
    mov [rax + 4], ecx              ; add slot + this endpoint
    mov rdi, rax
    add edi, [x_csz]                ; slot: copy, more context entries
    mov rsi, [rbp + D_OUTCTX]
    mov ecx, [rsi]
    and ecx, ~(31 << 27)
    mov edx, [iso_dci]
    shl edx, 27
    or ecx, edx
    mov [rdi], ecx
    mov ecx, [rsi + 4]
    mov [rdi + 4], ecx
    mov ecx, [rsi + 8]
    mov [rdi + 8], ecx
    mov eax, [iso_dci]              ; endpoint context
    inc eax
    imul eax, [x_csz]
    mov rdi, [x_input]
    add rdi, rax
    mov eax, [iso_ival]
    shl eax, 16
    mov ecx, [iso_esit]
    shr ecx, 16
    shl ecx, 24
    or eax, ecx
    mov [rdi], eax
    mov eax, [iso_mps]
    shl eax, 16
    mov ecx, [iso_burst]
    shl ecx, 8
    or eax, ecx
    mov ecx, 5 << 3                 ; isochronous IN, no error retries
    test byte [sel_ep], 0x80
    jnz .in
    mov ecx, 1 << 3                 ; (isochronous OUT: test builds)
.in:
    or eax, ecx
    mov [rdi + 4], eax
    mov rax, [iso_ring]
    or rax, 1
    mov [rdi + 8], eax
    shr rax, 32
    mov [rdi + 12], eax
    mov eax, [iso_esit]
    shl eax, 16
    or eax, [iso_esit]
    mov [rdi + 16], eax             ; max ESIT payload, average TRB length
    mov rax, [x_input]
    mov rcx, rax
    shr rcx, 32
    xor edx, edx
    movzx r8d, byte [rbp + D_SLOT]
    shl r8d, 24
    or r8d, T_CONFIG_EP << 10
    call command
    ret
.fail:
    stc
    ret

; Endpoint descriptor of interface vs_iface, setting sel_alt -> RSI
find_ep_desc:
    lea rsi, [cfg_buf]
    mov ecx, [cfg_len]
    add rcx, rsi
    xor edx, edx                    ; 1 = inside the right setting
.l:
    lea rax, [rsi + 2]
    cmp rax, rcx
    ja .no
    movzx eax, byte [rsi]
    cmp eax, 2
    jb .no
    cmp byte [rsi + 1], 4
    jne .ep
    xor edx, edx
    mov al, [rsi + 2]
    cmp al, [vs_iface]
    jne .next0
    mov al, [rsi + 3]
    cmp al, [sel_alt]
    jne .next0
    mov edx, 1
    jmp .next0
.ep:
    cmp byte [rsi + 1], 5
    jne .next0
    test edx, edx
    jz .next0
    mov al, [rsi + 2]
    cmp al, [sel_ep]
    je .yes
.next0:
    movzx eax, byte [rsi]
    add rsi, rax
    jmp .l
.yes:
    clc
    ret
.no:
    stc
    ret

; Queue one transfer descriptor (one service interval) at the ring
iso_queue:
    push rbx
    push r12
    push r13
    mov eax, [iso_idx]              ; its buffer: page number = ring index
    shl rax, 12
    add rax, [iso_bufs]
    mov rcx, rax
    shr rcx, 32
    mov edx, [iso_esit]
    mov r8d, [iso_burst]            ; last burst: all packets of the
    shl r8d, 16                     ;  interval (high speed: one burst)
    or r8d, (T_ISOCH << 10) | (1 << 5) | (1 << 2) | (1 << 31)
    mov rbx, [iso_ring]             ; IOC, ISP, start as soon as possible
    lea r12, [iso_idx]
    mov r13d, ISO_TRBS
    call ring_put
    pop r13
    pop r12
    pop rbx
    ret

iso_start:
    mov ecx, ISO_TRBS - 24          ; nearly fill the ring
.l:
    push rcx
    call iso_queue
    pop rcx
    dec ecx
    jnz .l
    mov byte [streaming], 1
iso_ring_bell:
    mov rbp, [cam_dev]
    movzx ecx, byte [rbp + D_SLOT]
    mov eax, [iso_dci]
    jmp doorbell

; A transfer event for the camera's isochronous endpoint (ev0..ev3)
iso_event:
    push rax
    push rcx
    push rdx
    push rsi
    mov eax, [ev3]
    shr eax, 16
    and eax, 31
    cmp eax, [iso_dci]
    jne .ret
    mov eax, [ev2]
    shr eax, 24                     ; completion code
    cmp eax, 63
    ja .count
    lea rcx, [cc_counts]
    inc dword [rcx + rax * 4]
.count:
    inc dword [iso_events]
    cmp eax, 1
    je .data
    cmp eax, 13                     ; short packet: normal for video
    je .data
    cmp eax, 14                     ; ring ran empty / overran
    je .requeue
    cmp eax, 15
    je .requeue
    jmp .requeue
.data:
    mov rsi, [ev0]                  ; which TRB -> its buffer
    sub rsi, [iso_ring]
    shr rsi, 4
    cmp rsi, ISO_TRBS
    jae .requeue
    shl rsi, 12
    add rsi, [iso_bufs]
    mov ecx, [iso_esit]
    mov edx, [ev2]
    and edx, 0xFFFFFF               ; bytes not transferred
    sub ecx, edx
    jbe .requeue
    add [iso_bytes], rcx
    call payload
.requeue:
    call iso_queue
    call iso_ring_bell
.ret:
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret
