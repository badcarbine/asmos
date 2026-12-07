; =============================================================================
;  hwpoll_net.inc - the network part of hwpoll: can this PC talk to the others
;  on the router, and what driver (if any) has to be written for it?
;
;  1. network chips on the PCI bus (Ethernet, Wi-Fi), with their IDs
;  2. which UEFI network protocols the firmware offers (Simple Network = raw
;     Ethernet frames through the firmware's own driver, no driver of ours)
;  3. for every Simple Network port: MAC, cable, and a live test - take the
;     port over for a few seconds, send a DHCP DISCOVER (asks the router for
;     an address offer, leases nothing), count what is heard, then hand the
;     port back to the firmware
;  4. a verdict: works as is / turn on the BIOS network stack / driver needed
; =============================================================================

SNP_START       equ 8
SNP_STOP        equ 16
SNP_INIT        equ 24
SNP_SHUTDOWN    equ 40
SNP_FILTERS     equ 48
SNP_GETSTATUS   equ 88
SNP_TRANSMIT    equ 96
SNP_RECEIVE     equ 104
SNP_MODE        equ 120

BS_CONNECT      equ 264
BS_OPEN_PROT    equ 280
BS_CLOSE_PROT   equ 288
BS_OPEN_INFO    equ 296

NET_LISTEN_MS   equ 4000
NET_MAX_PORTS   equ 4

sec_net:
    PUSHALL
    lea rsi, [s_t_net]
    call title
    mov byte [net_works], 0
    mov byte [net_heard], 0
    mov byte [net_snp], 0
    mov dword [net_nchips], 0
    mov dword [net_ntaken], 0

    ; ---- 1. network chips on the PCI bus ----
    OUT 'Network chips on the PCI bus:'
    call emits
    xor r12d, r12d
.bus:
    xor r13d, r13d
.dev:
    xor r14d, r14d
.fn:
    mov ebx, r12d
    shl ebx, 5
    or ebx, r13d
    shl ebx, 3
    or ebx, r14d
    shl ebx, 8
    xor ecx, ecx
    call cfg_rd
    cmp ax, 0xFFFF
    je .absent
    mov ecx, 8
    call cfg_rd
    shr eax, 24
    cmp al, 2                   ; class 02 = network controller
    jne .notnet
    call net_chip
.notnet:
    test r14d, r14d
    jnz .nextfn
    mov ecx, 0x0C
    call cfg_rd
    test eax, 0x00800000
    jz .nextdev
.nextfn:
    inc r14d
    cmp r14d, 8
    jb .fn
    jmp .nextdev
.absent:
    test r14d, r14d
    jnz .nextfn
.nextdev:
    inc r13d
    cmp r13d, 32
    jb .dev
    inc r12d
    cmp r12d, 256
    jb .bus
    cmp dword [net_nchips], 0
    jne .proto
    OUT '  none (a USB network adapter would not show here)'
    call emits

    ; ---- 2. firmware network protocols ----
.proto:
    call emit
    OUT 'Firmware network support (UEFI protocol handles):'
    call emits
    lea rbx, [net_protos]
    xor r12d, r12d              ; position in the line
.pl:
    cmp dword [rbx], 0
    je .pdone
    lea rdi, [$$]               ; where the program was loaded
    mov esi, [rbx + 4]          ; name
    add rsi, rdi
    test r12d, r12d
    jnz .pin
    OUT '  '
.pin:
    call out_s
    OUT ' '
    mov edx, [rbx]              ; GUID
    add rdx, rdi
    call count_handles
    call out_dec
    OUT '   '
    inc r12d
    cmp r12d, 5
    jb .pn
    call emits
    xor r12d, r12d
.pn:
    add rbx, 8
    jmp .pl
.pdone:
    test r12d, r12d
    jz .ports
    call emits

    ; ---- 3. each Simple Network port ----
.ports:
    mov ecx, 2                  ; ByProtocol
    lea rdx, [guid_snp]
    xor r8d, r8d
    lea r9, [tmp_n]
    lea r10, [tmp_ptr]
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi
    test rax, rax
    jnz .verdict
    mov rax, [tmp_ptr]
    mov [net_handles], rax
    mov rax, [tmp_n]
    mov [net_nh], rax
    ; real ports have a device path; the rest are software layers of the
    ; firmware's own stack (they vanish once the real port is taken over)
    xor r15d, r15d
    mov dword [net_nports], 0
    mov dword [net_nsoft], 0
.pp:
    cmp r15, [net_nh]
    jae .ppd
    mov rax, [net_handles]
    mov rcx, [rax + r15 * 8]
    lea rdx, [guid_devpath]
    lea r8, [tmp_ptr3]
    mov rax, [bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi
    test rax, rax
    jnz .soft
    mov rsi, [tmp_ptr3]         ; the last node of the path
    xor edx, edx
.ln:
    cmp byte [rsi], 0x7F
    je .lnd
    movzx edx, word [rsi]       ; type | subtype << 8
    movzx eax, word [rsi + 2]
    cmp eax, 4
    jb .lnd
    add rsi, rax
    jmp .ln
.lnd:
    cmp edx, 0x0C03             ; IPv4, IPv6, URI, DNS: a boot layer on a port
    je .soft
    cmp edx, 0x0D03
    je .soft
    cmp edx, 0x1803
    je .soft
    cmp edx, 0x1F03
    je .soft
    jmp .real
.soft:
    inc dword [net_nsoft]
    jmp .ppn
.real:
    mov eax, [net_nports]
    cmp eax, NET_MAX_PORTS
    jae .ppn
    mov rdx, [net_handles]
    mov rcx, [rdx + r15 * 8]
    lea rdx, [net_ports]
    mov [rdx + rax * 8], rcx
    inc dword [net_nports]
.ppn:
    inc r15
    jmp .pp
.ppd:
    cmp dword [net_nsoft], 0
    je .ports2
    OUT '  ('
    mov eax, [net_nsoft]
    call out_dec
    OUT ' more Simple Network handle(s): the firmware IPv4/IPv6 network-boot'
    call emit
    OUT '   layers on top of a port, not ports of their own - skipped)'
    call emit
.ports2:
    xor r15d, r15d
.port:
    cmp r15d, [net_nports]
    jae .freeh
    lea rax, [net_ports]
    mov rcx, [rax + r15 * 8]
    mov eax, r15d
    call net_port
    inc r15
    jmp .port
.freeh:
    xor r12d, r12d              ; let the firmware's stack bind again
.rc:
    cmp r12d, [net_ntaken]
    jae .rcd
    lea rax, [net_taken]
    mov rcx, [rax + r12 * 8]
    xor edx, edx
    xor r8d, r8d
    mov r9d, 1
    mov rax, [bs]
    mov rax, [rax + BS_CONNECT]
    call efi
    inc r12d
    jmp .rc
.rcd:
    cmp dword [net_ntaken], 0
    je .fh
    call emit
    OUT 'All ports handed back to the firmware.'
    call emit
.fh:
    mov rcx, [net_handles]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi

    ; ---- 4. verdict ----
.verdict:
    call emit
    mov dword [line_color], 0xFFD166
    OUT 'Network verdict (for the AsmOS LAN chat room):'
    call emits
    cmp byte [net_works], 0
    je .v2
    mov dword [line_color], 0x7FE07F
    OUT '  Ethernet works through the firmware: the router answered.'
    call emits
    mov dword [line_color], 0x7FE07F
    OUT '  The chat room needs no network driver of its own on this PC.'
    call emits
    jmp .vend
.v2:
    cmp byte [net_heard], 0
    je .v3
    mov dword [line_color], 0x7FE07F
    OUT '  Ethernet works through the firmware (frames were heard), but no'
    call emits
    mov dword [line_color], 0x7FE07F
    OUT '  DHCP answer came back. Fine for the chat room (no driver needed).'
    call emits
    jmp .vend
.v3:
    cmp byte [net_snp], 0
    je .v4
    mov dword [line_color], 0xFF9966
    OUT '  The firmware has an Ethernet port, but nothing was heard on it.'
    call emits
    mov dword [line_color], 0xFF9966
    OUT '  Is the cable in, and the router on? Then run "hwpoll net" again.'
    call emits
    jmp .vend
.v4:
    mov dword [line_color], 0xFF9966
    OUT '  The firmware offers no Ethernet port (Simple Network protocol).'
    call emits
    mov dword [line_color], 0xFF9966
    OUT '  Try first: BIOS setup -> turn on "Network Stack" / "PXE Boot" /'
    call emits
    mov dword [line_color], 0xFF9966
    OUT '  "LAN option ROM", save, and run "hwpoll net" again. If it stays'
    call emits
    mov dword [line_color], 0xFF9966
    OUT '  like this, AsmOS needs its own driver for the chip(s) listed above.'
    call emits
.vend:
    POPALL
    ret

; EBX = PCI address of a network function: one line
net_chip:
    PUSHALL
    inc dword [net_nchips]
    xor ecx, ecx
    call cfg_rd
    mov r12d, eax               ; vendor | device << 16
    mov ecx, 8
    call cfg_rd
    mov r13d, eax               ; class
    mov ecx, 0x2C
    call cfg_rd
    mov r14d, eax               ; subsystem
    OUT '  '
    mov eax, ebx
    shr eax, 16
    mov ecx, 2
    call out_hex
    mov al, ':'
    call out_c
    mov eax, ebx
    shr eax, 11
    and eax, 31
    call out_hex
    mov al, '.'
    call out_c
    mov eax, ebx
    shr eax, 8
    and eax, 7
    mov ecx, 1
    call out_hex
    OUT '  '
    movzx eax, r12w
    mov ecx, 4
    call out_hex
    mov al, ':'
    call out_c
    mov eax, r12d
    shr eax, 16
    call out_hex
    OUT '  sub '
    mov eax, r14d
    mov ecx, 8
    call out_hex
    OUT '  '
    mov eax, r13d
    shr eax, 16
    and eax, 0xFF
    lea rsi, [s_nc_eth]
    test eax, eax
    jz .k
    lea rsi, [s_nc_wifi]
    cmp eax, 0x80
    je .k
    lea rsi, [s_nc_other]
.k:
    call out_s
    mov ecx, 52
    call out_pad
    lea rsi, [net_vendors]      ; vendor name
.v:
    mov eax, [rsi]
    test eax, eax
    jz .vu
    cmp ax, r12w
    je .vf
    add rsi, 24
    jmp .v
.vf:
    add rsi, 4
    call out_s
    jmp .vd
.vu:
    OUT '(vendor not in the list)'
.vd:
    call emits
    POPALL
    ret

; RDX = protocol GUID -> RAX = how many handles carry it
count_handles:
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    mov ecx, 2
    xor r8d, r8d
    lea r9, [tmp_n]
    lea r10, [tmp_ptr]
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi
    test rax, rax
    mov eax, 0
    jnz .r
    mov rcx, [tmp_ptr]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi
    mov rax, [tmp_n]
.r:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    ret

; RCX = Simple Network handle, EAX = port number (0-based)
net_port:
    PUSHALL
    mov [np_handle], rcx
    mov byte [net_snp], 1
    mov byte [np_open], 0
    mov byte [np_started], 0
    mov byte [np_inited], 0
    call emit
    mov dword [line_color], 0x88CCFF
    OUT 'Ethernet port '
    inc eax
    call out_dec
    OUT ': '
    mov rcx, [np_handle]
    call out_devpath
    call emits

    ; who has it open already (the firmware's own network stack)?
    mov rcx, [np_handle]
    lea rdx, [guid_snp]
    lea r8, [tmp_ptr]
    lea r9, [tmp_n]
    mov rax, [bs]
    mov rax, [rax + BS_OPEN_INFO]
    call efi
    xor r12d, r12d
    test rax, rax
    jnz .noinfo
    mov rsi, [tmp_ptr]
    mov rcx, [tmp_n]
.oi:
    test rcx, rcx
    jz .oid
    test dword [rsi + 16], 0x10 ; BY_DRIVER
    jz .oin
    inc r12d
.oin:
    add rsi, 24
    dec rcx
    jmp .oi
.oid:
    mov rcx, [tmp_ptr]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi
.noinfo:

    ; take it over: EXCLUSIVE stops the firmware's stack from eating frames
    mov r15, [api_tab]
    api IMAGE_HANDLE
    mov [np_agent], rax
    mov rcx, [np_handle]
    lea rdx, [guid_snp]
    lea r8, [np_snp]
    mov r9, [np_agent]
    xor r10d, r10d
    mov r11d, 0x20              ; EFI_OPEN_PROTOCOL_EXCLUSIVE
    mov rax, [bs]
    mov rax, [rax + BS_OPEN_PROT]
    call efi
    mov [np_st_open], rax
    test rax, rax
    jnz .shared
    mov byte [np_open], 1
    jmp .have
.shared:
    mov rcx, [np_handle]        ; could not: just look at it
    lea rdx, [guid_snp]
    lea r8, [np_snp]
    mov rax, [bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi
    test rax, rax
    jz .have
    OUT '  could not open it: '
    call out_x
    call emits
    jmp .r
.have:
    mov rbx, [np_snp]
    mov r13, [rbx + SNP_MODE]
    OUT '  MAC '
    lea rsi, [r13 + 552]        ; CurrentAddress
    mov ecx, [r13 + 4]          ; HwAddressSize
    call out_mac
    OUT '   type '
    movzx eax, byte [r13 + 648]
    call out_dec
    cmp byte [r13 + 648], 1
    jne .nt
    OUT ' (Ethernet)'
.nt:
    OUT '   max packet '
    mov eax, [r13 + 12]
    call out_dec
    OUT '   header '
    mov eax, [r13 + 8]
    call out_dec
    OUT '   state '
    mov eax, [r13]
    call out_dec
    call emits
    OUT '  firmware network stack bound to it: '
    lea rsi, [s_yes]
    test r12d, r12d
    jnz .bnd
    lea rsi, [s_no]
.bnd:
    call out_s
    OUT '   receive filters it can do: '
    mov eax, [r13 + 24]
    mov ecx, 2
    call out_hex
    call emits

    OUT '  took it over: '
    cmp byte [np_open], 0
    jne .tok
    OUT 'no ('
    mov rax, [np_st_open]
    call out_x
    OUT ', shared with the firmware)'
    jmp .t2
.tok:
    OUT 'ok'
.t2:
    ; Start / Initialize as needed
    cmp dword [r13], 0
    jne .started
    mov rcx, rbx
    mov rax, [rbx + SNP_START]
    call efi
    OUT '   start '
    call out_st
    test rax, rax
    jnz .fail
    mov byte [np_started], 1
.started:
    cmp dword [r13], 2
    je .inited
    mov rcx, rbx
    xor edx, edx
    xor r8d, r8d
    mov rax, [rbx + SNP_INIT]
    call efi
    OUT '   initialize '
    call out_st
    test rax, rax
    jnz .fail
    mov byte [np_inited], 1
.inited:
    mov edx, [r13 + 24]         ; unicast | broadcast | all multicast
    and edx, 0x01 | 0x04 | 0x10
    mov rcx, rbx
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
    xor r11d, r11d
    mov rax, [rbx + SNP_FILTERS]
    call efi
    OUT '   filters '
    call out_st
    call emits

    OUT '  cable: '
    lea rsi, [s_cable_unk]
    cmp byte [r13 + 651], 0     ; MediaPresentSupported
    je .cab
    lea rsi, [s_cable_in]
    cmp byte [r13 + 652], 0     ; MediaPresent
    jne .cab
    lea rsi, [s_cable_out]
.cab:
    call out_s
    call emits

    ; listen, sending a DHCP DISCOVER at the start and halfway
    rdtsc
    xor eax, edx
    mov [np_xid], eax
    call build_discover
    mov dword [np_sent], 0
    mov dword [np_rx], 0
    mov dword [np_bc], 0
    mov dword [np_mc], 0
    mov dword [np_uc], 0
    mov dword [np_ip4], 0
    mov dword [np_arp], 0
    mov dword [np_ip6], 0
    mov dword [np_oth], 0
    mov dword [np_offer], 0
    mov qword [np_txerr], 0
    xor r14d, r14d              ; milliseconds
.lis:
    cmp r14d, 0
    je .send
    cmp r14d, NET_LISTEN_MS / 2
    jne .rx
.send:
    call send_discover
.rx:
    mov qword [np_rxlen], 2048
    mov rcx, rbx
    xor edx, edx                ; HeaderSize: not wanted
    lea r8, [np_rxlen]
    lea r9, [np_rxbuf]
    xor r10d, r10d
    xor r11d, r11d
    mov qword [efi_a7], 0
    mov rax, [rbx + SNP_RECEIVE]
    call efi
    test rax, rax
    jnz .idle
    call net_frame
    jmp .rx
.idle:
    mov ecx, 1000               ; 1 ms
    mov rax, [bs]
    mov rax, [rax + BS_STALL]
    call efi
    inc r14d
    cmp r14d, NET_LISTEN_MS
    jb .lis

    OUT '  sent a DHCP DISCOVER: '
    mov eax, [np_sent]
    call out_dec
    OUT ' of 2 went out'
    cmp qword [np_txerr], 0
    je .te
    OUT ' (error '
    mov rax, [np_txerr]
    call out_x
    mov al, ')'
    call out_c
.te:
    call emits
    OUT '  heard in 4 s: '
    mov eax, [np_rx]
    call out_dec
    OUT ' frames ('
    mov eax, [np_bc]
    call out_dec
    OUT ' broadcast, '
    mov eax, [np_mc]
    call out_dec
    OUT ' multicast, '
    mov eax, [np_uc]
    call out_dec
    OUT ' to us)   IPv4 '
    mov eax, [np_ip4]
    call out_dec
    OUT '  ARP '
    mov eax, [np_arp]
    call out_dec
    OUT '  IPv6 '
    mov eax, [np_ip6]
    call out_dec
    OUT '  other '
    mov eax, [np_oth]
    call out_dec
    call emits
    cmp dword [np_rx], 0
    je .nohear
    mov byte [net_heard], 1
.nohear:
    OUT '  router (DHCP server): '
    cmp dword [np_offer], 0
    jne .off
    OUT 'no answer'
    call emits
    jmp .done
.off:
    mov byte [net_works], 1
    OUT 'offered '
    lea rsi, [np_yiaddr]
    call out_ip
    OUT ' from '
    lea rsi, [np_server]
    call out_ip
    OUT '  (nothing was leased)'
    mov dword [line_color], 0x7FE07F
    call emits
    jmp .done
.fail:
    call emits
.done:
    ; hand it back as it was
    cmp byte [np_inited], 0
    je .h1
    mov rcx, rbx
    mov rax, [rbx + SNP_SHUTDOWN]
    call efi
.h1:
    cmp byte [np_started], 0
    je .h2
    mov rcx, rbx
    mov rax, [rbx + SNP_STOP]
    call efi
.h2:
    cmp byte [np_open], 0
    je .r
    mov rcx, [np_handle]
    lea rdx, [guid_snp]
    mov r8, [np_agent]
    xor r9d, r9d
    mov rax, [bs]
    mov rax, [rax + BS_CLOSE_PROT]
    call efi
    mov eax, [net_ntaken]       ; reconnected once all ports are done
    lea rdx, [net_taken]
    mov rcx, [np_handle]
    mov [rdx + rax * 8], rcx
    inc dword [net_ntaken]
.r:
    POPALL
    ret

; RAX = status: "ok" or the error code
out_st:
    test rax, rax
    jnz .e
    OUT 'ok'
    ret
.e:
    push rax
    OUT 'failed '
    pop rax
    jmp out_x

; RSI = address bytes, ECX = how many
out_mac:
    push rax
    push rcx
    push rdx
    push rsi
    mov edx, ecx
    test edx, edx
    jz .d
    cmp edx, 32
    jbe .l
    mov edx, 6
.l:
    lodsb
    movzx eax, al
    mov ecx, 2
    call out_hex
    dec edx
    jz .d
    mov al, ':'
    call out_c
    jmp .l
.d:
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; RSI = 4 bytes -> "a.b.c.d"
out_ip:
    push rax
    push rcx
    push rsi
    mov ecx, 4
.l:
    lodsb
    movzx eax, al
    call out_dec
    dec ecx
    jz .d
    mov al, '.'
    call out_c
    jmp .l
.d:
    pop rsi
    pop rcx
    pop rax
    ret

; np_txbuf <- a broadcast DHCP DISCOVER from this port's MAC; np_txlen
build_discover:
    PUSHALL
    lea rdi, [np_txbuf]
    mov ecx, 600
    xor eax, eax
    rep stosb
    lea rdi, [np_txbuf]
    mov dword [rdi], -1         ; destination: broadcast
    mov word [rdi + 4], -1
    mov eax, [r13 + 552]        ; source: our MAC
    mov [rdi + 6], eax
    mov ax, [r13 + 556]
    mov [rdi + 10], ax
    mov word [rdi + 12], 0x0008 ; IPv4
    ; IPv4 header at 14
    mov byte [rdi + 14], 0x45
    mov word [rdi + 16], 0x4801 ; total 20 + 8 + 300 = 328 = 0x0148
    mov byte [rdi + 22], 64     ; TTL
    mov byte [rdi + 23], 17     ; UDP
    mov dword [rdi + 30], -1    ; to 255.255.255.255 (from 0.0.0.0)
    lea rsi, [rdi + 14]         ; header checksum
    xor eax, eax
    mov ecx, 10
.ck:
    movzx edx, word [rsi]
    xchg dl, dh
    add eax, edx
    add rsi, 2
    loop .ck
    mov edx, eax
    shr edx, 16
    and eax, 0xFFFF
    add eax, edx
    mov edx, eax
    shr edx, 16
    add eax, edx
    not eax
    xchg al, ah
    mov [rdi + 24], ax
    ; UDP at 34: 68 -> 67, length 308, no checksum
    mov word [rdi + 34], 0x4400
    mov word [rdi + 36], 0x4300
    mov word [rdi + 38], 0x3401
    ; BOOTP at 42
    mov byte [rdi + 42], 1      ; request
    mov byte [rdi + 43], 1      ; Ethernet
    mov byte [rdi + 44], 6
    mov eax, [np_xid]
    mov [rdi + 46], eax
    mov word [rdi + 52], 0x0080 ; flags: broadcast the answer
    mov eax, [r13 + 552]        ; chaddr
    mov [rdi + 70], eax
    mov ax, [r13 + 556]
    mov [rdi + 74], ax
    mov dword [rdi + 278], 0x63538263   ; magic cookie
    lea rsi, [rdi + 282]
    mov dword [rsi], 0x37010135 ; 53=1 (DISCOVER), 55 (asks for):
    mov dword [rsi + 4], 0x06030103     ; 3 items: 1, 3, 6
    mov byte [rsi + 8], 0xFF            ; end
    mov qword [np_txlen], 14 + 328
    POPALL
    ret

; send np_txbuf on RBX's port, and collect the sent buffer back
send_discover:
    PUSHALL
    mov rcx, rbx
    xor edx, edx                ; HeaderSize 0: the frame is complete
    mov r8, [np_txlen]
    lea r9, [np_txbuf]
    xor r10d, r10d
    xor r11d, r11d
    mov qword [efi_a7], 0
    mov rax, [rbx + SNP_TRANSMIT]
    call efi
    test rax, rax
    jz .ok
    mov [np_txerr], rax
    jmp .r
.ok:
    inc dword [np_sent]
    mov r12d, 200               ; wait for the buffer to come back
.w:
    mov qword [np_txback], 0
    mov rcx, rbx
    xor edx, edx
    lea r8, [np_txback]
    mov rax, [rbx + SNP_GETSTATUS]
    call efi
    cmp qword [np_txback], 0
    jne .r
    mov ecx, 100
    mov rax, [bs]
    mov rax, [rax + BS_STALL]
    call efi
    dec r12d
    jnz .w
.r:
    POPALL
    ret

; a received frame in np_rxbuf (np_rxlen bytes): count it, spot a DHCP OFFER
net_frame:
    PUSHALL
    inc dword [np_rx]
    lea rsi, [np_rxbuf]
    cmp dword [rsi], -1
    jne .mc
    cmp word [rsi + 4], -1
    jne .mc
    inc dword [np_bc]
    jmp .ty
.mc:
    test byte [rsi], 1
    jz .uc
    inc dword [np_mc]
    jmp .ty
.uc:
    inc dword [np_uc]
.ty:
    movzx eax, word [rsi + 12]
    xchg al, ah
    cmp eax, 0x0806
    jne .t1
    inc dword [np_arp]
    jmp .r
.t1:
    cmp eax, 0x86DD
    jne .t2
    inc dword [np_ip6]
    jmp .r
.t2:
    cmp eax, 0x0800
    je .ip
    inc dword [np_oth]
    jmp .r
.ip:
    inc dword [np_ip4]
    cmp qword [np_rxlen], 14 + 20 + 8 + 240
    jb .r
    cmp byte [rsi + 23], 17     ; UDP
    jne .r
    movzx ecx, byte [rsi + 14]  ; IP header length
    and ecx, 15
    shl ecx, 2
    lea rdi, [rsi + 14 + rcx]   ; UDP
    cmp word [rdi], 0x4300      ; from port 67
    jne .r
    cmp word [rdi + 2], 0x4400  ; to port 68
    jne .r
    add rdi, 8                  ; BOOTP
    cmp byte [rdi], 2           ; reply
    jne .r
    mov eax, [rdi + 4]
    cmp eax, [np_xid]
    jne .r
    inc dword [np_offer]
    mov eax, [rdi + 16]         ; yiaddr
    mov [np_yiaddr], eax
    mov eax, [rsi + 26]         ; IP source = the server
    mov [np_server], eax
.r:
    POPALL
    ret

; ---- data ----------------------------------------------------------------------
s_t_net      db 'Network (Ethernet for the LAN chat room)', 0
s_p_net      db '  Network (a few seconds per Ethernet port)', 10, 0
w_net        db 'net', 0
s_nc_eth     db 'Ethernet', 0
s_nc_wifi    db 'Wi-Fi / other network', 0
s_nc_other   db 'network (other kind)', 0
s_yes        db 'yes', 0
s_no         db 'no', 0
s_cable_in   db 'plugged in', 0
s_cable_out  db 'NOT plugged in (or the link is down)', 0
s_cable_unk  db 'not reported by the firmware', 0

guid_snp:    GUID 0xA19832B9, 0xAC25, 0x11D3, 0x9A, 0x2D, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D
guid_nii:    GUID 0x1ACED566, 0x76ED, 0x4218, 0xBC, 0x81, 0x76, 0x7F, 0x1F, 0x97, 0x7A, 0x89
guid_mnp:    GUID 0xF36FF770, 0xA7E1, 0x42CF, 0x9E, 0xD2, 0x56, 0xF0, 0xF2, 0x71, 0xF4, 0x4C
guid_ip4:    GUID 0xC51711E7, 0xB4BF, 0x404A, 0xBF, 0xB8, 0x0A, 0x04, 0x8E, 0xF1, 0xFF, 0xE4
guid_udp4:   GUID 0x83F01464, 0x99BD, 0x45E5, 0xB3, 0x83, 0xAF, 0x63, 0x05, 0xD8, 0xE9, 0xE6
guid_dhcp4:  GUID 0x9D9A39D8, 0xBD42, 0x4A73, 0xA4, 0xD5, 0x8E, 0xE9, 0x4B, 0xE1, 0x13, 0x80
guid_pxe:    GUID 0x03C4E603, 0xAC28, 0x11D3, 0x9A, 0x2D, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D
guid_ip6:    GUID 0xEC835DD3, 0xFE0F, 0x617B, 0xA6, 0x21, 0xB3, 0x50, 0xC3, 0xE1, 0x33, 0x88
guid_http:   GUID 0xBDC8E6AF, 0xD9BC, 0x4379, 0xA7, 0x2A, 0xE0, 0xC4, 0xE7, 0x5D, 0xAE, 0x1C
guid_wifi2:  GUID 0x1B0FB9BF, 0x699D, 0x4FDD, 0xA7, 0xC3, 0x25, 0x46, 0x68, 0x1B, 0xF6, 0x3B
guid_usbio:  GUID 0x2B2F68D6, 0x0CD2, 0x44CF, 0x8E, 0x8B, 0xBB, 0xA2, 0x0B, 0x1B, 0x5B, 0x75

n_snp        db 'Simple Network', 0
n_nii        db 'UNDI', 0
n_mnp        db 'MNP', 0
n_ip4        db 'IPv4', 0
n_udp4       db 'UDP4', 0
n_dhcp4      db 'DHCP4', 0
n_pxe        db 'PXE', 0
n_ip6        db 'IPv6', 0
n_http       db 'HTTP', 0
n_wifi2      db 'Wi-Fi', 0
n_usbio      db 'USB devices', 0

align 8
net_protos:                     ; GUID, name (file offsets: add the load address)
    dd guid_snp, n_snp
    dd guid_nii, n_nii
    dd guid_mnp, n_mnp
    dd guid_ip4, n_ip4
    dd guid_udp4, n_udp4
    dd guid_dhcp4, n_dhcp4
    dd guid_pxe, n_pxe
    dd guid_ip6, n_ip6
    dd guid_http, n_http
    dd guid_wifi2, n_wifi2
    dd guid_usbio, n_usbio
    dd 0, 0

net_vendors:                    ; vendor ID (dd), name (20 bytes)
    dd 0x8086
    db 'Intel', 0
    times 14 db 0
    dd 0x10EC
    db 'Realtek', 0
    times 12 db 0
    dd 0x1969
    db 'Qualcomm Atheros', 0
    times 3 db 0
    dd 0x168C
    db 'Qualcomm Atheros', 0
    times 3 db 0
    dd 0x17CB
    db 'Qualcomm', 0
    times 11 db 0
    dd 0x14E4
    db 'Broadcom', 0
    times 11 db 0
    dd 0x14C3
    db 'MediaTek', 0
    times 11 db 0
    dd 0x1D6A
    db 'Aquantia/Marvell', 0
    times 3 db 0
    dd 0x11AB
    db 'Marvell', 0
    times 12 db 0
    dd 0x1AF4
    db 'virtio (QEMU)', 0
    times 6 db 0
    dd 0x1B4B
    db 'Marvell', 0
    times 12 db 0
    dd 0

align 8
net_handles  dq 0
net_nh       dq 0
net_nchips   dd 0
net_ntaken   dd 0
net_nports   dd 0
net_nsoft    dd 0
align 8
net_taken    times NET_MAX_PORTS dq 0
net_ports    times NET_MAX_PORTS dq 0
net_works    db 0
net_heard    db 0
net_snp      db 0
np_open      db 0
np_started   db 0
np_inited    db 0
align 8
np_handle    dq 0
np_agent     dq 0
np_snp       dq 0
np_st_open   dq 0
np_txlen     dq 0
np_txback    dq 0
np_txerr     dq 0
np_rxlen     dq 0
np_xid       dd 0
np_sent      dd 0
np_rx        dd 0
np_bc        dd 0
np_mc        dd 0
np_uc        dd 0
np_ip4       dd 0
np_arp       dd 0
np_ip6       dd 0
np_oth       dd 0
np_offer     dd 0
np_yiaddr    dd 0
np_server    dd 0
align 16
np_txbuf     times 600 db 0
np_rxbuf     times 2048 db 0
