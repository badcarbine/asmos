; =============================================================================
;  netboot.inc - AsmOS started over the network by the AsmOS Netboot app
;
;  When the firmware loaded AsmOS from the network (PXE), the network card it
;  came through carries the firmware's PXE Base Code protocol, already set up:
;  an address from the router, and the server's address. netboot_sync then
;
;    1. fetches the file list asmos/sync/<mac>.txt from the server (TFTP):
;           ASMOS-SYNC 1
;           F <bytes> <crc-32 in hex> /programs/qwen.bin
;           ...
;           END
;    2. finds the AsmOS drive: the FAT volume with a \models folder, else one
;       with \programs. No other drive is ever written (a Windows boot
;       partition on the same PC is left alone);
;    3. copies every listed file whose size or CRC-32 differs from the copy on
;       that drive (asmos/f/<mac>/<path> on the server), creating folders;
;    4. reports to the server (UDP port 41230) and makes that drive the one
;       AsmOS mounts, so autorun (whose \autorun.txt came with the list) runs
;       what the app chose for this PC.
;
;  NET_REPORT (API) sends one status line to the server: the app shows it.
; =============================================================================

PXE_MTFTP       equ 40
PXE_UDPWRITE    equ 48
PXE_UDPREAD     equ 56
PXE_MODE        equ 104
NB_PORT         equ 41230
NB_BLKSIZE      equ 1468            ; TFTP block: fills an Ethernet frame
NBF_OPEN        equ 8               ; EFI_FILE_PROTOCOL
NBF_CLOSE       equ 16
NBF_DELETE      equ 24
NBF_READ        equ 32
NBF_WRITE       equ 40
NB_RD           equ 1
NB_RW           equ 3
NB_CREATE       equ 0x8000000000000003

; When started from the network, the firmware connects only the network card
; on its way here, so USB sticks and other disks may have no drivers yet.
; Connect every controller (recursively) so the drive shows up.
nb_connect:
    SAVE
    call nb_pxe
    jc .ret
    xor ecx, ecx                ; LocateHandleBuffer(AllHandles, ...)
    xor edx, edx
    xor r8d, r8d
    lea r9, [nb_hcount]
    lea r10, [nb_hbuf]
    mov rax, [bs]
    EFI5 [rax + BS_LOCATE_HBUF], r10
    test rax, rax
    jnz .ret
    xor r12d, r12d
.l:
    cmp r12, [nb_hcount]
    jae .free
    mov rax, [nb_hbuf]
    mov rcx, [rax + r12 * 8]
    xor edx, edx
    xor r8d, r8d
    mov r9d, 1                  ; Recursive
    mov rax, [bs]
    EFI [rax + BS_CONNECT]
    inc r12
    jmp .l
.free:
    mov rcx, [nb_hbuf]
    mov rax, [bs]
    EFI [rax + BS_FREE_POOL]
.ret:
    RESTORE
    ret

netboot_sync:
    SAVE
    mov qword [nb_vol], 0
    call nb_pxe                 ; -> RBX = PXE Base Code, CF=1 if not netbooted
    jc .ret
    mov r12, [rbx + PXE_MODE]
    lea rsi, [r12 + 5940]       ; the server: from the PXE reply,
    cmp byte [r12 + 12], 0
    jne .srv
    lea rsi, [r12 + 2996]       ; the proxy offer,
    cmp byte [r12 + 10], 0
    jne .srv
    lea rsi, [r12 + 1524]       ; or the DHCP answer (siaddr)
.srv:
    mov eax, [rsi + 20]
    test eax, eax
    jz .ret
    mov [nb_server], eax
    lea rsi, [r12 + 1524 + 28]  ; this PC's MAC (chaddr)
    cmp byte [r12 + 9], 0
    jne .mac
    lea rsi, [r12 + 52 + 28]
.mac:
    lea rdi, [nb_mac]
    mov ecx, 6
.mh:
    lodsb
    call nb_hex2
    loop .mh
    mov byte [rdi], 0
    mov eax, [r12 + 20]         ; this PC's address
    mov [nb_ip], eax
    mov byte [nb_on], 1
    mov dword [nb_updated], 0
    mov dword [nb_total], 0

    lea rsi, [s_nb_from]
    mov eax, 0x7FDBFF
    call con_puts_color
    lea rsi, [nb_server]
    call nb_con_ip
    lea rsi, [s_nb_this]
    call con_puts
    lea rsi, [nb_ip]
    call nb_con_ip
    mov al, 10
    call con_putc

    lea rdi, [nb_path]          ; the file list
    lea rsi, [s_nb_sync]
    call nb_strcpy
    lea rsi, [nb_mac]
    call nb_strcpy
    lea rsi, [s_nb_txt]
    call nb_strcpy
    lea rsi, [nb_path]
    call nb_get
    jc .nolist
    mov [nb_list], rax
    mov [nb_listpg], rdx
    call nb_find_vol
    jc .novol
    call nb_copy_all
    mov rcx, [nb_root]
    mov rax, [rcx + NBF_CLOSE]
    EFI rax
    mov rax, [nb_list]
    mov rdx, [nb_listpg]
    call nb_free
    lea rsi, [s_nb_copied]      ; "Copied N changed file(s) (M up to date)"
    call con_puts
    mov eax, [nb_updated]
    call con_print_dec
    lea rsi, [s_nb_copied2]
    call con_puts
    mov eax, [nb_total]
    sub eax, [nb_updated]
    call con_print_dec
    lea rsi, [s_nb_copied3]
    call con_puts
    lea rdi, [nb_msg]           ; report: "boot updated N of M files"
    lea rsi, [s_nb_rep]
    call nb_strcpy
    mov eax, [nb_updated]
    call nb_dec
    lea rsi, [s_nb_rep2]
    call nb_strcpy
    mov eax, [nb_total]
    call nb_dec
    lea rsi, [s_nb_rep3]
    call nb_strcpy
    lea rsi, [nb_msg]
    call nb_send
    jmp .ret
.nolist:
    lea rsi, [s_nb_nolist]
    mov eax, 0xFF7070
    call con_puts_color
    lea rsi, [s_nb_r_nolist]
    call nb_send
    jmp .ret
.novol:
    mov rax, [nb_list]
    mov rdx, [nb_listpg]
    call nb_free
    call nb_ramdisk             ; no AsmOS drive: run from one in memory
    jnc .ram
    lea rsi, [s_nb_novol]
    mov eax, 0xFF7070
    call con_puts_color
    lea rsi, [s_nb_r_novol]
    call nb_send
    jmp .ret
.ram:
    lea rsi, [s_nb_ram]
    mov eax, 0x7FDBFF
    call con_puts_color
    lea rsi, [s_nb_r_ram]
    call nb_send
.ret:
    RESTORE
    ret

; After netboot_sync: mount the AsmOS drive it found (fresh, after the copies)
netboot_mount:
    SAVE
    mov rax, [nb_vol]
    test rax, rax
    jz .r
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
    mov eax, ecx
    call fs_mount
.r:
    RESTORE
    ret

; -> RBX = the PXE Base Code protocol AsmOS was loaded through, started;
; CF=1 if AsmOS was not started from the network. Looked up each time: a
; program (hwpoll) may have taken the card over and given it back.
nb_pxe:
    push rax
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    mov rcx, [image_handle]
    lea rdx, [loaded_image_guid]
    lea r8, [nb_tmp]
    mov rax, [bs]
    EFI [rax + BS_HANDLE_PROT]
    test rax, rax
    jnz .no
    mov rax, [nb_tmp]
    mov rcx, [rax + 24]         ; DeviceHandle
    lea rdx, [nb_pxe_guid]
    lea r8, [nb_tmp]
    mov rax, [bs]
    EFI [rax + BS_HANDLE_PROT]
    test rax, rax
    jnz .no
    mov rbx, [nb_tmp]
    mov rax, [rbx + PXE_MODE]
    cmp byte [rax], 0           ; Started
    je .no
    clc
    jmp .r
.no:
    stc
.r:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rax
    ret

; RAX = function, RCX, RDX, R8, R9, and nb_a[0..6] = arguments 5-11
nb_call:
    push rbp
    mov rbp, rsp
    and rsp, -16
    sub rsp, 96
    mov r10, [nb_a]
    mov [rsp + 32], r10
    mov r10, [nb_a + 8]
    mov [rsp + 40], r10
    mov r10, [nb_a + 16]
    mov [rsp + 48], r10
    mov r10, [nb_a + 24]
    mov [rsp + 56], r10
    mov r10, [nb_a + 32]
    mov [rsp + 64], r10
    mov r10, [nb_a + 40]
    mov [rsp + 72], r10
    mov r10, [nb_a + 48]
    mov [rsp + 80], r10
    call rax
    mov rsp, rbp
    pop rbp
    ret

; RSI = file name on the server -> RAX = its bytes (zero-terminated),
; RCX = length, RDX = pages to free (nb_free); CF=1 if it could not be had
nb_get:
    push rbx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    push r12
    push r13
    call nb_pxe
    jc .fail
    mov r12, rsi
    mov qword [nb_size], 0      ; its size first (TFTP tsize)
    lea rax, [nb_size]
    mov [nb_a], rax
    mov qword [nb_a + 8], 0
    lea rax, [nb_server]
    mov [nb_a + 16], rax
    mov [nb_a + 24], r12
    mov qword [nb_a + 32], 0
    mov qword [nb_a + 40], 0
    mov rcx, rbx
    mov edx, 1                  ; EFI_PXE_BASE_CODE_TFTP_GET_FILE_SIZE
    xor r8d, r8d
    xor r9d, r9d
    mov rax, [rbx + PXE_MTFTP]
    call nb_call
    test rax, rax
    jnz .fail
    mov rax, [nb_size]
    add rax, 4096 + 4095
    shr rax, 12
    mov r13, rax                ; pages
    xor ecx, ecx
    mov edx, 2
    mov r8, r13
    lea r9, [nb_tmp]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jnz .fail
    mov rax, r13
    shl rax, 12
    mov [nb_bufsz], rax
    mov qword [nb_blk], NB_BLKSIZE
    lea rax, [nb_bufsz]
    mov [nb_a], rax
    lea rax, [nb_blk]
    mov [nb_a + 8], rax
    lea rax, [nb_server]
    mov [nb_a + 16], rax
    mov [nb_a + 24], r12
    mov qword [nb_a + 32], 0
    mov qword [nb_a + 40], 0
    mov rcx, rbx
    mov edx, 2                  ; EFI_PXE_BASE_CODE_TFTP_READ_FILE
    mov r8, [nb_tmp]
    xor r9d, r9d
    mov rax, [rbx + PXE_MTFTP]
    call nb_call
    test rax, rax
    jnz .freefail
    mov rax, [nb_tmp]
    mov rcx, [nb_bufsz]
    mov byte [rax + rcx], 0
    mov rdx, r13
    clc
    jmp .r
.freefail:
    mov rax, [nb_tmp]
    mov rdx, r13
    call nb_free
.fail:
    stc
.r:
    pop r13
    pop r12
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rbx
    ret

; RAX = memory, RDX = pages
nb_free:
    push rax
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    mov rcx, rax
    mov rax, [bs]
    EFI [rax + BS_FREE_PAGES]
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rax
    ret

; -> nb_root = the AsmOS drive's root folder, nb_vol = its handle; CF=1 if none
nb_find_vol:
    SAVE
    mov ecx, 2                  ; ByProtocol
    lea rdx, [nb_sfs_guid]
    xor r8d, r8d
    lea r9, [nb_hcount]
    lea r10, [nb_hbuf]
    mov rax, [bs]
    EFI5 [rax + BS_LOCATE_HBUF], r10
    test rax, rax
    jnz .none
    lea r15, [w_nb_models]      ; first a drive with \models, then \programs
.pass:
    xor r12d, r12d
.h:
    cmp r12, [nb_hcount]
    jae .next_pass
    mov rax, [nb_hbuf]
    mov rcx, [rax + r12 * 8]
    lea rdx, [nb_sfs_guid]
    lea r8, [nb_tmp]
    mov rax, [bs]
    EFI [rax + BS_HANDLE_PROT]
    test rax, rax
    jnz .n
    mov rcx, [nb_tmp]           ; OpenVolume
    lea rdx, [nb_root]
    mov rax, [rcx + 8]
    EFI rax
    test rax, rax
    jnz .n
    mov rcx, [nb_root]
    lea rdx, [nb_tmp]
    mov r8, r15
    mov r9d, NB_RD
    xor eax, eax
    mov rbx, [rcx + NBF_OPEN]
    EFI5 rbx, rax
    test rax, rax
    jz .found
    mov rcx, [nb_root]
    mov rax, [rcx + NBF_CLOSE]
    EFI rax
.n:
    inc r12
    jmp .h
.next_pass:
    lea rax, [w_nb_programs]
    cmp r15, rax
    je .freenone
    mov r15, rax
    jmp .pass
.found:
    mov rcx, [nb_tmp]
    mov rax, [rcx + NBF_CLOSE]
    EFI rax
    mov rax, [nb_hbuf]
    mov rax, [rax + r12 * 8]
    mov [nb_vol], rax
    mov rcx, [nb_hbuf]
    mov rax, [bs]
    EFI [rax + BS_FREE_POOL]
    RESTORE
    clc
    ret
.freenone:
    mov rcx, [nb_hbuf]
    mov rax, [bs]
    EFI [rax + BS_FREE_POOL]
.none:
    RESTORE
    stc
    ret

; The file list in nb_list: copy what changed onto nb_root
nb_copy_all:
    SAVE
    mov rsi, [nb_list]
    lea rdi, [s_nb_magic]
    call nb_starts
    jne .r
.line:
    cmp byte [rsi], 0           ; to the next line
    je .r
    cmp byte [rsi], 10
    je .nl
    inc rsi
    jmp .line
.nl:
    inc rsi
    cmp word [rsi], 'F '
    jne .line
    add rsi, 2
    call nb_num_dec             ; -> RAX
    mov r13, rax                ; size
    call nb_num_hex
    mov r14d, eax               ; CRC-32
    cmp byte [rsi], ' '
    jne .line
    inc rsi
    lea rdi, [nb_spath]         ; the path, to the end of the line
    xor ecx, ecx
.p:
    mov al, [rsi]
    cmp al, 13
    jbe .pe
    cmp ecx, 250
    jae .pe
    mov [rdi + rcx], al
    inc rsi
    inc ecx
    jmp .p
.pe:
    mov byte [rdi + rcx], 0
    inc dword [nb_total]
    push rsi
    call nb_sync_file
    pop rsi
    jmp .line
.r:
    RESTORE
    ret

; nb_spath ("/programs/qwen.bin"), R13 = size, R14D = CRC-32: make the copy
; on nb_root the same
nb_sync_file:
    SAVE
    lea rsi, [nb_spath]         ; UTF-16, with backslashes
    lea rdi, [nb_wpath]
.w:
    movzx eax, byte [rsi]
    cmp al, '/'
    jne .w1
    mov al, '\'
.w1:
    stosw
    inc rsi
    test eax, eax
    jnz .w
    ; the copy on the drive: the same?
    mov rcx, [nb_root]
    lea rdx, [nb_file]
    lea r8, [nb_wpath]
    mov r9d, NB_RD
    xor eax, eax
    mov rbx, [rcx + NBF_OPEN]
    EFI5 rbx, rax
    test rax, rax
    jnz .fetch
    lea rax, [r13 + 4096 + 4095]
    shr rax, 12
    mov r12, rax                ; pages
    xor ecx, ecx
    mov edx, 2
    mov r8, r12
    lea r9, [nb_tmp]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jnz .close_fetch
    lea rax, [r13 + 1]          ; one more than expected: a longer file shows
    mov [nb_size], rax
    mov rcx, [nb_file]
    lea rdx, [nb_size]
    mov r8, [nb_tmp]
    mov rax, [rcx + NBF_READ]
    EFI rax
    mov rcx, [nb_file]
    mov rax, [rcx + NBF_CLOSE]
    EFI rax
    xor ebx, ebx                ; 1 = the same
    cmp [nb_size], r13
    jne .cmpd
    mov rsi, [nb_tmp]
    mov rcx, r13
    call nb_crc32
    cmp eax, r14d
    jne .cmpd
    inc ebx
.cmpd:
    mov rax, [nb_tmp]
    mov rdx, r12
    call nb_free
    test ebx, ebx
    jnz .ret                    ; up to date
    jmp .fetch
.close_fetch:
    mov rcx, [nb_file]
    mov rax, [rcx + NBF_CLOSE]
    EFI rax
.fetch:
    lea rdi, [nb_path]          ; asmos/f/<mac>/<path>
    lea rsi, [s_nb_f]
    call nb_strcpy
    lea rsi, [nb_mac]
    call nb_strcpy
    lea rsi, [nb_spath]
    call nb_strcpy
    lea rsi, [nb_path]
    call nb_get
    jc .bad
    mov r15, rax                ; data
    mov r12, rdx                ; pages
    cmp rcx, r13
    jne .damaged
    mov rsi, rax
    call nb_crc32
    cmp eax, r14d
    jne .damaged
    call nb_mkdirs
    mov rcx, [nb_root]          ; replace the old copy
    lea rdx, [nb_file]
    lea r8, [nb_wpath]
    mov r9d, NB_RW
    xor eax, eax
    mov rbx, [rcx + NBF_OPEN]
    EFI5 rbx, rax
    test rax, rax
    jnz .create
    mov rcx, [nb_file]
    mov rax, [rcx + NBF_DELETE]
    EFI rax
.create:
    mov rcx, [nb_root]
    lea rdx, [nb_file]
    lea r8, [nb_wpath]
    mov r9, NB_CREATE
    xor eax, eax
    mov rbx, [rcx + NBF_OPEN]
    EFI5 rbx, rax
    test rax, rax
    jnz .wfail
    mov [nb_size], r13
    mov rcx, [nb_file]
    lea rdx, [nb_size]
    mov r8, r15
    mov rax, [rcx + NBF_WRITE]
    EFI rax
    mov rbx, rax
    mov rcx, [nb_file]
    mov rax, [rcx + NBF_CLOSE]
    EFI rax
    test rbx, rbx
    jnz .wfail
    inc dword [nb_updated]
    lea rsi, [s_nb_upd]
    call con_puts
    lea rsi, [nb_spath]
    call con_puts
    mov al, 10
    call con_putc
    jmp .free
.damaged:
    lea rsi, [s_nb_damaged]
    jmp .msg
.wfail:
    lea rsi, [s_nb_wfail]
.msg:
    mov eax, 0xFF7070
    call con_puts_color
    lea rsi, [nb_spath]
    call con_puts
    mov al, 10
    call con_putc
.free:
    mov rax, r15
    mov rdx, r12
    call nb_free
    jmp .ret
.bad:
    lea rsi, [s_nb_nofile]
    mov eax, 0xFF7070
    call con_puts_color
    lea rsi, [nb_spath]
    call con_puts
    mov al, 10
    call con_putc
.ret:
    RESTORE
    ret

; Make the folders of nb_wpath on nb_root
nb_mkdirs:
    SAVE
    lea rbx, [nb_wpath + 2]     ; after the leading '\'
.l:
    movzx eax, word [rbx]
    test eax, eax
    jz .r
    cmp eax, '\'
    jne .n
    mov word [rbx], 0
    mov rcx, [nb_root]
    lea rdx, [nb_tmp]
    lea r8, [nb_wpath]
    mov r9, NB_CREATE
    mov eax, 0x10               ; a directory
    mov r10, [rcx + NBF_OPEN]
    EFI5 r10, rax
    test rax, rax
    jnz .put
    mov rcx, [nb_tmp]
    mov rax, [rcx + NBF_CLOSE]
    EFI rax
.put:
    mov word [rbx], '\'
.n:
    add rbx, 2
    jmp .l
.r:
    RESTORE
    ret

; RSI = text: "ASMOS1 <mac> <text>" to the server. CF=1 if not netbooted.
nb_send:
    SAVE
    cmp byte [nb_on], 0
    je .no
    call nb_pxe
    jc .no
    lea rdi, [nb_pkt]
    push rsi
    lea rsi, [s_nb_hdr]
    call nb_strcpy
    lea rsi, [nb_mac]
    call nb_strcpy
    mov al, ' '
    stosb
    pop rsi
    lea rcx, [nb_pkt + 500]
.c:
    cmp rdi, rcx
    jae .ce
    lodsb
    test al, al
    jz .ce
    stosb
    jmp .c
.ce:
    lea rax, [nb_pkt]
    sub rdi, rax
    mov [nb_pktlen], rdi
    mov word [nb_dport], NB_PORT
    mov word [nb_sport], 0
    mov qword [nb_a], 0         ; gateway
    mov qword [nb_a + 8], 0     ; source address: this PC's
    lea rax, [nb_sport]
    mov [nb_a + 16], rax
    mov qword [nb_a + 24], 0    ; no header
    mov qword [nb_a + 32], 0
    lea rax, [nb_pktlen]
    mov [nb_a + 40], rax
    lea rax, [nb_pkt]
    mov [nb_a + 48], rax
    mov rcx, rbx
    mov edx, 0x0008             ; any source port
    lea r8, [nb_server]
    lea r9, [nb_dport]
    mov rax, [rbx + PXE_UDPWRITE]
    call nb_call
    RESTORE
    clc
    ret
.no:
    RESTORE
    stc
    ret

; ---- a drive in memory, for a PC with no AsmOS stick --------------------------------
; The server builds a FAT32 image of AsmOS, the programs, the schemes and this
; PC's autorun.txt, and sends it without its zero pages:
;   "ASMOSRAM", u64 size, u32 runs, u32 0, then per run: u64 offset, u64 length, bytes
; It becomes a disk here (our own Block I/O on a new handle), so the firmware's
; FAT driver and AsmOS's own both see it like a USB stick. CF=1 if none came.
nb_ramdisk:
    SAVE
    lea rdi, [nb_path]
    lea rsi, [s_nb_ram_path]
    call nb_strcpy
    lea rsi, [nb_mac]
    call nb_strcpy
    lea rsi, [s_nb_img]
    call nb_strcpy
    lea rsi, [nb_path]
    call nb_get
    jc .fail
    mov r12, rax                ; the download
    mov r13, rdx                ; its pages
    mov rax, 'ASMOSRAM'
    cmp [r12], rax
    jne .bad
    mov r14, [r12 + 8]          ; disk size
    test r14, 511
    jnz .bad
    mov rax, r14
    add rax, 4095
    shr rax, 12
    mov [nb_ram_pg], rax
    xor ecx, ecx
    mov edx, 2
    mov r8, rax
    lea r9, [nb_ram]
    mov rax, [bs]
    EFI [rax + BS_ALLOC_PAGES]
    test rax, rax
    jnz .bad
    mov rdi, [nb_ram]           ; zeros, then the runs
    mov rcx, [nb_ram_pg]
    shl rcx, 9
    xor eax, eax
    cld
    rep stosq
    mov ebx, [r12 + 16]         ; runs
    lea rsi, [r12 + 24]
.run:
    test ebx, ebx
    jz .ran
    mov rdi, [rsi]              ; offset
    mov rcx, [rsi + 8]          ; length
    add rsi, 16
    mov rax, rdi
    add rax, rcx
    cmp rax, r14
    ja .bad2
    add rdi, [nb_ram]
    rep movsb
    dec ebx
    jmp .run
.ran:
    mov rax, r12
    mov rdx, r13
    call nb_free
    mov rax, r14                ; Block I/O: media and functions
    shr rax, 9
    dec rax
    mov [nb_media + 24], rax    ; LastBlock
    lea rax, [nb_media]
    mov [nb_bio + 8], rax
    lea rax, [nb_bio_reset]
    mov [nb_bio + 16], rax
    lea rax, [nb_bio_read]
    mov [nb_bio + 24], rax
    lea rax, [nb_bio_write]
    mov [nb_bio + 32], rax
    lea rax, [nb_bio_reset]     ; FlushBlocks: nothing to flush
    mov [nb_bio + 40], rax
    mov qword [nb_ram_h], 0
    lea rcx, [nb_ram_h]
    lea rdx, [nb_dp_guid]
    xor r8d, r8d                ; EFI_NATIVE_INTERFACE
    lea r9, [nb_dp]
    mov rax, [bs]
    EFI [rax + BS_INSTALL_PROT]
    test rax, rax
    jnz .fail
    lea rcx, [nb_ram_h]
    lea rdx, [blkio_guid]
    xor r8d, r8d
    lea r9, [nb_bio]
    mov rax, [bs]
    EFI [rax + BS_INSTALL_PROT]
    test rax, rax
    jnz .fail
    mov rcx, [nb_ram_h]         ; the firmware's FAT driver (for programs
    xor edx, edx                ; that use its file protocol)
    xor r8d, r8d
    mov r9d, 1
    mov rax, [bs]
    EFI [rax + BS_CONNECT]
    call scan_volumes
    mov rax, [nb_ram_h]
    mov [nb_vol], rax           ; netboot_mount mounts it
    RESTORE
    clc
    ret
.bad2:
    mov rax, [nb_ram]
    mov rdx, [nb_ram_pg]
    call nb_free
.bad:
    mov rax, r12
    mov rdx, r13
    call nb_free
.fail:
    RESTORE
    stc
    ret

; Block I/O functions, called by the firmware (Microsoft x64 calling convention)
nb_bio_reset:
    xor eax, eax
    ret

; RCX = This, EDX = MediaId, R8 = LBA, R9 = BufferSize, [RSP + 40] = Buffer
nb_bio_read:
    push rsi
    push rdi
    call nb_bio_range           ; -> RSI = disk address, RCX = bytes, or RAX = error
    jc .r
    mov rdi, [rsp + 16 + 40]
    cld
    rep movsb
    xor eax, eax
.r:
    pop rdi
    pop rsi
    ret

nb_bio_write:
    push rsi
    push rdi
    call nb_bio_range
    jc .r
    mov rdi, rsi
    mov rsi, [rsp + 16 + 40]
    cld
    rep movsb
    xor eax, eax
.r:
    pop rdi
    pop rsi
    ret

nb_bio_range:
    mov rax, 0x8000000000000004 ; EFI_BAD_BUFFER_SIZE
    test r9, 511
    jnz .err
    mov rax, 0x8000000000000002 ; EFI_INVALID_PARAMETER
    mov rcx, r9
    shr rcx, 9
    add rcx, r8
    jc .err
    mov rsi, [nb_media + 24]
    inc rsi
    cmp rcx, rsi
    ja .err
    mov rsi, r8
    shl rsi, 9
    add rsi, [nb_ram]
    mov rcx, r9
    clc
    ret
.err:
    stc
    ret

; ---- models on the AsmOS Netboot app's Mac, for qwen.bin ----------------------------
; API: RDI = model name -> RAX = its size in bytes, or -1
api_net_size:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    mov rsi, rdi
    lea rdi, [nb_path]
    push rsi
    lea rsi, [s_nb_msize]
    call nb_strcpy
    pop rsi
    call nb_name_cpy
    jc .no
    lea rsi, [nb_path]
    call nb_get
    jc .no
    push rax
    push rdx
    mov rsi, rax
    call nb_num_dec
    mov rbx, rax
    pop rdx
    pop rax
    call nb_free
    mov rax, rbx
    jmp .r
.no:
    mov rax, -1
.r:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; API: RDI = model name, RSI = offset, RDX = length, RCX = buffer -> RAX = 0, or
; an error (-1: not started from the network). Fetched in pieces of 16 MB.
NB_MCHUNK equ 16 << 20
api_net_read:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                ; name
    mov r13, rsi                ; offset
    mov r14, rdx                ; left
    mov r15, rcx                ; buffer
    call nb_pxe
    mov rax, -1
    jc .r
.piece:
    xor eax, eax
    test r14, r14
    jz .r
    mov rcx, NB_MCHUNK
    cmp rcx, r14
    jbe .n
    mov rcx, r14
.n:
    mov [nb_mlen], rcx
    ; Which way is faster depends on the PC's firmware and network card, so
    ; the first full piece goes by windows (nb_bulk), the second by TFTP, and
    ; the rest the way that took less time.
    call nb_ticks
    mov [nb_t0], rax
    cmp byte [nb_bslow], 0
    jne .tftp
    cmp byte [nb_bfast], 0
    jne .bulk
    cmp qword [nb_tb], 0        ; windows timed: now TFTP
    jne .tftp
.bulk:
    mov [nb_bname], r12
    mov [nb_boff], r13
    mov [nb_bbuf], r15
    call nb_bulk
    jc .bfail
    cmp byte [nb_bfast], 0
    jne .bok
    cmp qword [nb_mlen], NB_MCHUNK  ; only a full piece is a fair test
    jne .bok
    call nb_ticks
    sub rax, [nb_t0]
    or rax, 1
    mov [nb_tb], rax
.bok:
    mov rax, [nb_mlen]
    jmp .got
.bfail:
    mov byte [nb_bslow], 1      ; not answered: TFTP from now on
.tftp:
    lea rdi, [nb_path]          ; asmos/m/<name>/<offset>/<length>
    lea rsi, [s_nb_m]
    call nb_strcpy
    mov rsi, r12
    call nb_name_cpy
    mov rax, -1
    jc .r
    mov al, '/'
    stosb
    mov rax, r13
    call nb_dec64
    mov al, '/'
    stosb
    mov rax, [nb_mlen]
    call nb_dec64
    mov byte [rdi], 0
    mov dword [nb_mtry], 3
.try:
    mov rax, [nb_mlen]
    mov [nb_bufsz], rax
    mov qword [nb_blk], NB_BLKSIZE
    lea rax, [nb_bufsz]
    mov [nb_a], rax
    lea rax, [nb_blk]
    mov [nb_a + 8], rax
    lea rax, [nb_server]
    mov [nb_a + 16], rax
    lea rax, [nb_path]
    mov [nb_a + 24], rax
    mov qword [nb_a + 32], 0
    mov qword [nb_a + 40], 0
    mov rcx, rbx
    mov edx, 2                  ; EFI_PXE_BASE_CODE_TFTP_READ_FILE
    mov r8, r15
    xor r9d, r9d
    mov rax, [rbx + PXE_MTFTP]
    call nb_call
    test rax, rax
    jnz .again
    mov rax, [nb_bufsz]
    cmp rax, [nb_mlen]
    je .tgot
    mov rax, 0x8000000000000007 ; EFI_DEVICE_ERROR: short
.again:
    dec dword [nb_mtry]
    jnz .try
    jmp .r
.tgot:
    cmp byte [nb_bslow], 0      ; the TFTP test piece: decide
    jne .got
    cmp byte [nb_bfast], 0
    jne .got
    cmp qword [nb_mlen], NB_MCHUNK
    jne .got
    call nb_ticks
    sub rax, [nb_t0]
    cmp rax, [nb_tb]
    mov byte [nb_bfast], 1
    jae .tdone
    mov byte [nb_bfast], 0
    mov byte [nb_bslow], 1
.tdone:
    mov rax, [nb_mlen]
.got:
    add r13, rax
    add r15, rax
    sub r14, rax
    jmp .piece
.r:
    pop r15
    pop r14
    pop r13
    pop r12
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ---- models, fast: windows of UDP packets instead of TFTP's one block per answer -------
; (the server's bulk_loop describes the packets). [nb_bname] = model name,
; [nb_boff] = offset, [nb_mlen] = length (16 MB at most), [nb_bbuf] = where.
; CF=1 if the server did not answer.
NB_BSRV  equ 41231
NB_BME   equ 41232
NB_BPAY  equ 1440
nb_bulk:
    SAVE
    call nb_pxe                 ; -> RBX
    jc .fail
    inc dword [nb_breq]
    mov rax, [nb_mlen]
    add rax, NB_BPAY - 1
    xor edx, edx
    mov ecx, NB_BPAY
    div rcx
    mov [nb_bcount], eax
    lea rdi, [nb_bmap]
    mov ecx, 2048 / 8
    xor eax, eax
    cld
    rep stosq
    mov dword [nb_bneed], 0
    mov dword [nb_bgot], 0
    mov dword [nb_btries], 0
.ask:
    call nb_bulk_ask
.recv:
    call nb_bulk_recv
    jc .quiet
    cmp dword [nb_bhdr], 'ASD1'
    jne .recv
    mov eax, [nb_bhdr + 4]
    cmp eax, [nb_breq]
    jne .recv
    mov dword [nb_btries], 0
    mov eax, [nb_bhdr + 8]      ; packet index
    cmp eax, [nb_bcount]
    jae .recv
    movzx ecx, word [nb_bhdr + 14]
    cmp ecx, NB_BPAY
    ja .recv
    mov edi, eax                ; it must end inside the piece
    imul rdi, rdi, NB_BPAY
    lea rdx, [rdi + rcx]
    cmp rdx, [nb_mlen]
    ja .recv
    bts dword [nb_bmap], eax
    jc .flag                    ; had it already
    add rdi, [nb_bbuf]
    lea rsi, [nb_bpay]
    rep movsb
    inc dword [nb_bgot]
    mov eax, [nb_bgot]
    cmp eax, [nb_bcount]
    je .done
.flag:
    test byte [nb_bhdr + 12], 1 ; the last of a window: say where to go on
    jz .recv
    call nb_bulk_need
    jmp .ask
.quiet:
    inc dword [nb_btries]
    cmp dword [nb_btries], 3
    ja .fail
    call nb_bulk_need
    jmp .ask
.done:
    mov eax, [nb_bcount]        ; "all here"
    mov [nb_bneed], eax
    call nb_bulk_ask
    RESTORE
    clc
    ret
.fail:
    RESTORE
    stc
    ret

nb_ticks:                       ; -> RAX = time-stamp counter
    push rdx
    rdtsc
    shl rdx, 32
    or rax, rdx
    pop rdx
    ret

nb_bulk_need:                   ; nb_bneed = the first packet still missing
    mov eax, [nb_bneed]
.l:
    cmp eax, [nb_bcount]
    jae .r
    bt dword [nb_bmap], eax
    jnc .r
    inc eax
    jmp .l
.r:
    mov [nb_bneed], eax
    ret

nb_bulk_ask:                    ; RBX = PXE: "ASR1" request offset length needed name
    SAVE
    lea rdi, [nb_pkt]
    mov eax, 'ASR1'
    stosd
    mov eax, [nb_breq]
    stosd
    mov rax, [nb_boff]
    stosq
    mov eax, [nb_mlen]
    stosd
    mov eax, [nb_bneed]
    stosd
    mov rsi, [nb_bname]
    call nb_name_cpy
    inc rdi
    lea rax, [nb_pkt]
    sub rdi, rax
    mov [nb_pktlen], rdi
    mov word [nb_dport], NB_BSRV
    mov word [nb_sport], NB_BME
    mov qword [nb_a], 0         ; gateway
    mov qword [nb_a + 8], 0     ; source address: this PC's
    lea rax, [nb_sport]
    mov [nb_a + 16], rax
    mov qword [nb_a + 24], 0
    mov qword [nb_a + 32], 0
    lea rax, [nb_pktlen]
    mov [nb_a + 40], rax
    lea rax, [nb_pkt]
    mov [nb_a + 48], rax
    mov rcx, rbx
    xor edx, edx                ; from port NB_BME, where the answers come
    lea r8, [nb_server]
    lea r9, [nb_dport]
    mov rax, [rbx + PXE_UDPWRITE]
    call nb_call
    RESTORE
    ret

nb_bulk_recv:                   ; RBX = PXE -> nb_bhdr, nb_bpay; CF=1 if none came
    SAVE
    mov qword [nb_bhsz], 16
    mov qword [nb_bbsz], NB_BPAY
    mov word [nb_bport], NB_BME
    lea rax, [nb_bsip]          ; from any address and port, to port NB_BME
    mov [nb_a], rax
    lea rax, [nb_bsport]
    mov [nb_a + 8], rax
    lea rax, [nb_bhsz]
    mov [nb_a + 16], rax
    lea rax, [nb_bhdr]
    mov [nb_a + 24], rax
    lea rax, [nb_bbsz]
    mov [nb_a + 32], rax
    lea rax, [nb_bpay]
    mov [nb_a + 40], rax
    mov rcx, rbx
    mov edx, 0x0007             ; any source address and port, any destination address
    lea r8, [nb_bdip]
    lea r9, [nb_bport]
    mov rax, [rbx + PXE_UDPREAD]
    call nb_call
    test rax, rax
    jnz .no
    RESTORE
    clc
    ret
.no:
    RESTORE
    stc
    ret

; RSI = a model name -> appended at RDI (RDI ends on the zero); CF=1 if it is
; empty, too long or has characters a name must not have
nb_name_cpy:
    push rcx
    mov ecx, 120
.l:
    lodsb
    test al, al
    jz .end
    cmp al, '/'
    je .bad
    cmp al, '\'
    je .bad
    cmp al, ' '
    jbe .bad
    cmp al, 127
    jae .bad
    stosb
    loop .l
.bad:
    mov byte [rdi], 0
    pop rcx
    stc
    ret
.end:
    mov byte [rdi], 0
    cmp ecx, 120
    je .bad
    pop rcx
    clc
    ret

nb_dec64:                       ; RAX -> decimal at RDI (RDI ends after it)
    push rax
    push rbx
    push rcx
    push rdx
    mov ebx, 10
    xor ecx, ecx
.d:
    xor edx, edx
    div rbx
    push rdx
    inc ecx
    test rax, rax
    jnz .d
.o:
    pop rax
    add al, '0'
    stosb
    loop .o
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; API: RDI = status line for the AsmOS Netboot app -> RAX = 0, or 1 if
; AsmOS was not started from the network
api_net_report:
    push rsi
    mov rsi, rdi
    call nb_send
    pop rsi
    mov eax, 0
    jnc .r
    inc eax
.r:
    ret

; ---- small helpers ----
; RSI = 4 bytes of address -> console "a.b.c.d"
nb_con_ip:
    SAVE
    mov rbx, rsi
    xor r12d, r12d
.l:
    movzx eax, byte [rbx + r12]
    call con_print_dec
    inc r12d
    cmp r12d, 4
    je .r
    mov al, '.'
    call con_putc
    jmp .l
.r:
    RESTORE
    ret

nb_hex2:                        ; AL -> two hex digits at RDI
    push rax
    push rbx
    lea rbx, [s_nb_hexd]
    movzx eax, al
    push rax
    shr eax, 4
    mov al, [rbx + rax]
    stosb
    pop rax
    and eax, 15
    mov al, [rbx + rax]
    stosb
    pop rbx
    pop rax
    ret

nb_strcpy:                      ; RSI -> RDI (RDI ends on the zero)
    push rax
.l:
    lodsb
    stosb
    test al, al
    jnz .l
    dec rdi
    pop rax
    ret

nb_dec:                         ; EAX -> decimal at RDI (RDI ends on the zero)
    push rax
    push rbx
    push rcx
    push rdx
    mov ebx, 10
    xor ecx, ecx
.d:
    xor edx, edx
    div ebx
    push rdx
    inc ecx
    test eax, eax
    jnz .d
.o:
    pop rax
    add al, '0'
    stosb
    loop .o
    mov byte [rdi], 0
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

nb_starts:                      ; RSI starts with RDI's text? ZF=1 if so
    push rax
    push rsi
    push rdi
.l:
    mov al, [rdi]
    test al, al
    jz .r
    cmp al, [rsi]
    jne .r
    inc rsi
    inc rdi
    jmp .l
.r:
    pop rdi
    pop rsi
    pop rax
    ret

nb_num_dec:                     ; RSI -> RAX (skips leading spaces)
    xor eax, eax
.sp:
    cmp byte [rsi], ' '
    jne .l
    inc rsi
    jmp .sp
.l:
    movzx ecx, byte [rsi]
    sub ecx, '0'
    cmp ecx, 9
    ja .r
    imul rax, rax, 10
    add rax, rcx
    inc rsi
    jmp .l
.r:
    ret

nb_num_hex:                     ; RSI -> EAX (skips leading spaces)
    xor eax, eax
.sp:
    cmp byte [rsi], ' '
    jne .l
    inc rsi
    jmp .sp
.l:
    movzx ecx, byte [rsi]
    cmp ecx, 'a'
    jae .lc
    sub ecx, '0'
    cmp ecx, 9
    ja .r
    jmp .add
.lc:
    sub ecx, 'a' - 10
    cmp ecx, 15
    ja .r
.add:
    shl eax, 4
    or eax, ecx
    inc rsi
    jmp .l
.r:
    ret

; RSI = data, RCX = bytes -> EAX = CRC-32 (as zlib's)
nb_crc32:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    lea rdi, [nb_crctab]
    cmp dword [rdi + 4], 0      ; the table, the first time
    jne .go
    xor edx, edx
.t:
    mov eax, edx
    mov ebx, 8
.tb:
    shr eax, 1
    jnc .tn
    xor eax, 0xEDB88320
.tn:
    dec ebx
    jnz .tb
    mov [rdi + rdx * 4], eax
    inc edx
    cmp edx, 256
    jb .t
.go:
    mov eax, -1
    test rcx, rcx
    jz .d
.l:
    movzx ebx, byte [rsi]
    xor bl, al
    shr eax, 8
    xor eax, [rdi + rbx * 4]
    inc rsi
    dec rcx
    jnz .l
.d:
    not eax
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; ---- data ----
s_nb_from     db 'Started from the network: server ', 0
s_nb_this     db ', this PC ', 0
s_nb_sync     db 'asmos/sync/', 0
s_nb_txt      db '.txt', 0
s_nb_f        db 'asmos/f/', 0
s_nb_magic    db 'ASMOS-SYNC 1', 0
s_nb_hdr      db 'ASMOS1 ', 0
s_nb_hexd     db '0123456789abcdef'
s_nb_upd      db '  updated ', 0
s_nb_copied   db 'Copied ', 0
s_nb_copied2  db ' changed file(s) to the AsmOS drive (', 0
s_nb_copied3  db ' up to date).', 10, 0
s_nb_rep      db 'boot updated ', 0
s_nb_rep2     db ' of ', 0
s_nb_rep3     db ' files', 0
s_nb_nolist   db 'Could not get the file list from the server: nothing copied.', 10, 0
s_nb_novol    db 'No AsmOS drive here (a FAT32 drive with \models or \programs): nothing copied.', 10, 0
s_nb_r_nolist db 'boot no file list', 0
s_nb_r_novol  db 'boot no AsmOS drive in this PC', 0
s_nb_ram      db 'No AsmOS drive here: running from a drive in memory sent by the Mac.', 10, 0
s_nb_r_ram    db 'boot running from memory (no AsmOS drive in this PC)', 0
s_nb_ram_path db 'asmos/ram/', 0
s_nb_img      db '.img', 0
s_nb_msize    db 'asmos/msize/', 0
s_nb_m        db 'asmos/m/', 0
s_nb_damaged  db '  arrived damaged, not copied: ', 0
s_nb_wfail    db '  could not write: ', 0
s_nb_nofile   db '  could not get from the server: ', 0
w_nb_models   dw __utf16__('\models'), 0
w_nb_programs dw __utf16__('\programs'), 0
align 4
nb_pxe_guid:                    ; 03C4E603-AC28-11D3-9A2D-0090273FC14D
    dd 0x03C4E603
    dw 0xAC28, 0x11D3
    db 0x9A, 0x2D, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D
nb_sfs_guid:                    ; 964E5B22-6459-11D2-8E39-00A0C969723B
    dd 0x964E5B22
    dw 0x6459, 0x11D2
    db 0x8E, 0x39, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B
nb_dp_guid:                     ; 09576E91-6D3F-11D2-8E39-00A0C969723B
    dd 0x09576E91
    dw 0x6D3F, 0x11D2
    db 0x8E, 0x39, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B
nb_dp:                          ; Vendor hardware node + end
    db 1, 4, 20, 0
    dd 0x41534D4F               ; (a GUID of our own: "ASMO" ...)
    dw 0x5241, 0x4D44
    db 0x8A, 0x21, 0x4E, 0x45, 0x54, 0x52, 0x41, 0x4D
    db 0x7F, 0xFF, 4, 0
align 8
nb_bio        dq 0x00010000, 0, 0, 0, 0, 0   ; EFI_BLOCK_IO_PROTOCOL
nb_media      dd 0              ; MediaId
              db 0, 1, 0, 0, 0  ; removable, present, partition, read-only, caching
              db 0, 0, 0
              dd 512, 0         ; BlockSize, IoAlign
              dd 0
              dq 0              ; LastBlock (offset 24)
nb_ram        dq 0
nb_ram_pg     dq 0
nb_ram_h      dq 0
nb_mlen       dq 0
nb_bname      dq 0
nb_boff       dq 0
nb_bbuf       dq 0
nb_bhsz       dq 0
nb_bbsz       dq 0
nb_breq       dd 0
nb_bcount     dd 0
nb_bneed      dd 0
nb_bgot       dd 0
nb_btries     dd 0
nb_bport      dw 0
nb_bsport     dw 0
nb_bslow      db 0              ; TFTP for models (windows did not answer, or were slower)
nb_bfast      db 0              ; windows for models (they were faster)
align 8
nb_t0         dq 0
nb_tb         dq 0              ; time of the piece sent by windows
align 8
nb_bsip       times 16 db 0
nb_bdip       times 16 db 0
nb_bhdr       times 16 db 0
nb_bpay       times NB_BPAY db 0
align 8
nb_bmap       times 2048 db 0
nb_mtry       dd 0, 0
nb_server     dd 0, 0, 0, 0     ; EFI_IP_ADDRESS (16 bytes)
nb_ip         dd 0
nb_on         db 0
              db 0, 0, 0
nb_updated    dd 0
nb_total      dd 0
nb_dport      dw 0
nb_sport      dw 0
              dd 0
nb_vol        dq 0
nb_root       dq 0
nb_file       dq 0
nb_tmp        dq 0
nb_size       dq 0
nb_bufsz      dq 0
nb_blk        dq 0
nb_list       dq 0
nb_listpg     dq 0
nb_hcount     dq 0
nb_hbuf       dq 0
nb_pktlen     dq 0
nb_a          times 7 dq 0
nb_mac        times 16 db 0
nb_path       times 300 db 0
nb_spath      times 260 db 0
nb_msg        times 64 db 0
nb_pkt        times 520 db 0
align 4
nb_wpath      times 260 dw 0
nb_crctab     times 256 dd 0
