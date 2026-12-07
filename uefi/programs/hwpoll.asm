; =============================================================================
;  hwpoll.asm - survey a PC for running a large language model on AsmOS
;
;      run hwpoll.bin            everything (takes a minute or two)
;      run hwpoll.bin nobench    skip the speed tests
;      run hwpoll.bin net        only the system name and the network (quick)
;
;  Collects what an AsmOS inference program needs to know about the machine
;  and saves it all to HWPOLL.TXT at the root of the USB stick (the report
;  is saved again after every section, so a hang still leaves a report):
;
;    * firmware, SMBIOS (model, BIOS, memory modules)
;    * CPU: every CPUID leaf, features (AVX2, FMA, AVX-512, VNNI...), caches,
;      topology, frequencies, control registers, power/turbo MSRs (Intel)
;    * memory: the UEFI memory map and how much can really be allocated
;    * ACPI tables, PCI devices with their capabilities (the NVIDIA GPU in
;      more detail: power state, PCIe link, chip ID, BAR sizes)
;    * network: Ethernet/Wi-Fi chips, the firmware's network protocols, and
;      a live test on each Ethernet port (a DHCP DISCOVER to the router)
;    * screen modes, disks (with a read speed test)
;    * speed tests: memory bandwidth and AVX2/FMA throughput on one core and
;      on all cores at once (through the firmware's MP Services)
;    * how the target model, Qwen3-Coder-30B-A3B, fits in this machine
;
;  It reads hardware and measures; the only things it changes are turning on
;  AVX in the CPU (CR4.OSXSAVE / XCR0) when the CPU has it, and the report
;  file. A short summary is shown on screen.
; =============================================================================
%include "asmos.inc"

LINE_MAX     equ 600
REP_SIZE     equ 4 * 1024 * 1024        ; report buffer
BENCH_SIZE   equ 1024 * 1024 * 1024     ; memory used by the speed tests
BENCH_SMALL  equ 256 * 1024 * 1024      ; ...if 1 GB can't be had
MAX_CPUS     equ 256
MAX_CHUNKS   equ 512

; UEFI boot services
BS_ALLOC_PAGES  equ 40
BS_FREE_PAGES   equ 48
BS_GET_MEMMAP   equ 56
BS_ALLOC_POOL   equ 64
BS_FREE_POOL    equ 72
BS_HANDLE_PROT  equ 152
BS_STALL        equ 248
BS_LOCATE_HBUF  equ 312
BS_LOCATE_PROT  equ 320

%macro GUID 11
    dd %1
    dw %2, %3
    db %4, %5, %6, %7, %8, %9, %10, %11
%endmacro

%macro PUSHALL 0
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
%macro POPALL 0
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

; text of a line: OUT 'literal'
%macro OUT 1
    jmp %%skip
%%s db %1, 0
%%skip:
    push rsi
    lea rsi, [%%s]
    call out_s
    pop rsi
%endmacro

; ---- entry -------------------------------------------------------------------
start:
    mov [api_tab], r15
    mov [args], rsi
    mov [entry_rsp], rsp
    api TEXT_SIZE
    mov [cols], eax
    sub edx, 2
    mov [page_rows], edx
    api SYSTEM_TABLE
    mov [st], rax
    mov rbx, [rax + 96]
    mov [bs], rbx

    mov byte [do_bench], 1
    mov rsi, [args]
    lea rdi, [w_nobench]
    call arg_is
    jne .a
    mov byte [do_bench], 0
.a:
    mov byte [net_only], 0
    lea rdi, [w_net]
    call arg_is
    jne .a2
    mov byte [net_only], 1
.a2:
    mov rcx, REP_SIZE           ; report buffer
    call alloc_pages
    test rax, rax
    jnz .rep
    lea rdi, [s_nomem]
    api PUTS
    mov eax, 1
    ret
.rep:
    mov [rep_buf], rax
    mov qword [rep_len], 0

    lea rdi, [s_banner]
    api PUTS
    call find_volume            ; where the report goes

    mov dword [line_color], 0xFFD166
    OUT 'AsmOS hardware report (hwpoll) - for planning a Qwen3-Coder-30B-A3B program'
    call emits
    call emit

    cmp byte [net_only], 0
    je .full
    lea rsi, [s_p_smbios]
    call progress
    call sec_smbios
    call save
    lea rsi, [s_p_net]
    call progress
    call sec_net
    call save
    jmp .report
.full:
    lea rsi, [s_p_firmware]
    call progress
    call sec_firmware
    call save
    lea rsi, [s_p_smbios]
    call progress
    call sec_smbios
    call save
    lea rsi, [s_p_cpu]
    call progress
    call sec_cpu
    call save
    call sec_cregs
    call save
    lea rsi, [s_p_mem]
    call progress
    call sec_memmap
    call save
    lea rsi, [s_p_acpi]
    call progress
    call sec_acpi
    call save
    lea rsi, [s_p_pci]
    call progress
    call sec_pci
    call save
    lea rsi, [s_p_net]
    call progress
    call sec_net
    call save
    lea rsi, [s_p_gop]
    call progress
    call sec_gop
    call save
    lea rsi, [s_p_disks]
    call progress
    call sec_disks
    call save
    lea rsi, [s_p_alloc]
    call progress
    call sec_alloc
    call save
    cmp byte [do_bench], 0
    je .nobench
    lea rsi, [s_p_bench1]
    call progress
    call sec_bench1
    call save
    lea rsi, [s_p_benchn]
    call progress
    call sec_benchn
    call save
.nobench:
    call sec_model
    call save

.report:
    mov dword [line_color], 0xFFD166
    call emits
    cmp byte [saved_ok], 0
    je .notsaved
    OUT 'Full report saved to \HWPOLL.TXT on the USB stick ('
    mov rax, [rep_len]
    call out_dec
    OUT ' bytes).'
    call emits
    jmp .end
.notsaved:
    mov dword [line_color], 0xFF7070
    OUT 'The report could not be saved: no writable FAT volume found.'
    call emits
.end:
    mov rax, [rep_buf]
    mov rcx, REP_SIZE
    call free_pages
    xor eax, eax
    ret

; RSI = arguments, RDI = word -> ZF=1 if the arguments are that word
arg_is:
    push rsi
    push rdi
.sp:
    cmp byte [rsi], ' '
    jne .l
    inc rsi
    jmp .sp
.l:
    mov al, [rdi]
    test al, al
    jz .end
    mov ah, [rsi]
    or ah, 0x20
    cmp al, ah
    jne .r
    inc rsi
    inc rdi
    jmp .l
.end:
    mov al, [rsi]
    cmp al, ' '
    je .yes
    test al, al
.r:
    pop rdi
    pop rsi
    ret
.yes:
    xor al, al
    jmp .r

; RSI = message: a progress line on screen only
progress:
    push rax
    push rdi
    push r15
    mov r15, [api_tab]
    mov rdi, 0x8899AA
    api COLOR
    mov rdi, rsi
    api PUTS
    mov rdi, 0xD8DEE9
    api COLOR
    inc dword [lines]
    pop r15
    pop rdi
    pop rax
    ret

; ---- UEFI calls ------------------------------------------------------------------
; RAX = function, RCX, RDX, R8, R9 = arguments 1-4, R10 = 5th, R11 = 6th,
; [efi_a7] = 7th. Returns RAX = status. RCX, RDX, R8-R11 are not kept.
efi:
    push rbp
    mov rbp, rsp
    and rsp, -16
    sub rsp, 64
    mov [rsp + 32], r10
    mov [rsp + 40], r11
    mov r10, [efi_a7]
    mov [rsp + 48], r10
    call rax
    mov rsp, rbp
    pop rbp
    ret

; RCX = bytes -> RAX = page-aligned memory (AllocateAnyPages), or 0
alloc_pages:
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    lea r8, [rcx + 4095]
    shr r8, 12
    xor ecx, ecx                ; AllocateAnyPages
    mov edx, 2                  ; EfiLoaderData
    lea r9, [tmp_ptr]
    mov rax, [bs]
    mov rax, [rax + BS_ALLOC_PAGES]
    call efi
    test rax, rax
    mov eax, 0
    jnz .r
    mov rax, [tmp_ptr]
.r:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    ret

; RAX = memory from alloc_pages, RCX = the same byte count
free_pages:
    test rax, rax
    jz .r
    push rax
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    lea rdx, [rcx + 4095]
    shr rdx, 12
    mov rcx, rax
    mov rax, [bs]
    mov rax, [rax + BS_FREE_PAGES]
    call efi
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    pop rax
.r:
    ret

; ---- output: lines go to the report; emits also puts them on screen ------------

out_c:                          ; AL
    push rdx
    cmp al, 32
    jb .q
    cmp al, 126
    jbe .ok
.q:
    mov al, '?'
.ok:
    mov edx, [lpos]
    cmp edx, LINE_MAX
    jae .full
    push rbx
    lea rbx, [line]
    mov [rbx + rdx], al
    pop rbx
    inc dword [lpos]
.full:
    pop rdx
    ret

out_s:                          ; RSI = zero-terminated string
    push rax
    push rsi
.l:
    lodsb
    test al, al
    jz .d
    call out_c
    jmp .l
.d:
    pop rsi
    pop rax
    ret

out_chars:                      ; RSI, ECX bytes (stops at a zero; trims spaces)
    push rax
    push rcx
    push rsi
    push rdi
    mov rdi, rsi
    xor eax, eax
.len:
    cmp eax, ecx
    jae .t
    cmp byte [rdi + rax], 0
    je .t
    inc eax
    jmp .len
.t:
    mov ecx, eax
.trim:
    test ecx, ecx
    jz .d
    cmp byte [rsi + rcx - 1], ' '
    jne .c
    dec ecx
    jmp .trim
.c:
    lodsb
    call out_c
    loop .c
.d:
    pop rdi
    pop rsi
    pop rcx
    pop rax
    ret

out_w:                          ; RSI = UTF-16 string (ASCII part shown)
    push rax
    push rsi
.l:
    lodsw
    test ax, ax
    jz .d
    call out_c
    jmp .l
.d:
    pop rsi
    pop rax
    ret

out_hex:                        ; RAX, ECX digits
    push rax
    push rbx
    push rcx
    push rdx
    mov rdx, rax
    mov ebx, 16
    sub ebx, ecx
    shl ebx, 2
    push rcx
    mov ecx, ebx
    rol rdx, cl
    pop rcx
.l:
    rol rdx, 4
    mov eax, edx
    and eax, 15
    lea rbx, [hexd]
    mov al, [rbx + rax]
    call out_c
    loop .l
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

out_x:                          ; RAX -> "0x" + 8 or 16 hex digits
    push rbx
    push rax
    push rcx
    push rax
    mov al, '0'
    call out_c
    mov al, 'x'
    call out_c
    pop rax
    mov ecx, 8
    mov rbx, rax
    shr rbx, 32
    jz .s
    mov ecx, 16
.s:
    call out_hex
    pop rcx
    pop rax
    pop rbx
    ret

out_dec:                        ; RAX unsigned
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
    call out_c
    loop .o
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

out_dec1:                       ; RAX = value in tenths -> "12.3"
    push rax
    push rdx
    push rbx
    xor edx, edx
    mov ebx, 10
    div rbx
    call out_dec
    mov al, '.'
    call out_c
    mov eax, edx
    call out_dec
    pop rbx
    pop rdx
    pop rax
    ret

out_size:                       ; RAX = bytes -> "512 KB", "16 MB", "31.8 GB"
    push rax
    push rdx
    push rcx
    cmp rax, 1024 * 1024
    jae .mb
    shr rax, 10
    call out_dec
    OUT ' KB'
    jmp .r
.mb:
    mov rcx, 1024 * 1024 * 1024
    cmp rax, rcx
    jae .gb
    shr rax, 20
    call out_dec
    OUT ' MB'
    jmp .r
.gb:
    shr rax, 20                 ; MB -> tenths of GB
    imul rax, rax, 10
    xor edx, edx
    mov ecx, 1024
    div rcx
    call out_dec1
    OUT ' GB'
.r:
    pop rcx
    pop rdx
    pop rax
    ret

out_pad:                        ; pad the line with spaces to column ECX
    push rax
.l:
    cmp [lpos], ecx
    jae .d
    mov al, ' '
    call out_c
    jmp .l
.d:
    pop rax
    ret

; the line -> report
emit:
    push rax
    push rcx
    push rsi
    push rdi
    mov rdi, [rep_buf]
    add rdi, [rep_len]
    mov rax, [rep_len]
    add rax, LINE_MAX + 2
    cmp rax, REP_SIZE
    jae .clr
    lea rsi, [line]
    mov ecx, [lpos]
    add [rep_len], rcx
    rep movsb
    mov word [rdi], 0x0A0D      ; CR LF
    add qword [rep_len], 2
.clr:
    mov dword [lpos], 0
    mov dword [line_color], 0xD8DEE9
    pop rdi
    pop rsi
    pop rcx
    pop rax
    ret

; the line -> report and screen
emits:
    push rax
    push rcx
    push rdx
    push rdi
    push r15
    mov r15, [api_tab]
    mov eax, [lpos]
    lea rdi, [line]
    mov byte [rdi + rax], 0
    mov edi, [line_color]
    api COLOR
    lea rdi, [line]
    api PUTS
    mov rdi, 10
    api PUTC
    mov rdi, 0xD8DEE9
    api COLOR
    mov eax, [lpos]
    xor edx, edx
    div dword [cols]
    inc eax
    add [lines], eax
    mov eax, [lines]
    cmp eax, [page_rows]
    jb .ok
    lea rdi, [s_more]
    api PUTS
    api GETKEY
    api CLEAR_TEXT
    mov dword [lines], 0
.ok:
    pop r15
    pop rdi
    pop rdx
    pop rcx
    pop rax
    jmp emit

title:                          ; RSI = section title
    call emit
    push rsi
    mov dword [line_color], 0xFFD166
    OUT '==== '
    pop rsi
    call out_s
    OUT ' ===='
    jmp emit

; ---- saving the report: through the firmware's own FAT driver -------------------

; Find the volume we booted from (the one with \EFI\BOOT\BOOTX64.EFI), or
; the first one, for the report
find_volume:
    PUSHALL
    mov qword [vol_root], 0
    mov ecx, 2                  ; ByProtocol
    lea rdx, [guid_sfs]
    xor r8d, r8d
    lea r9, [tmp_n]
    lea r10, [tmp_ptr]
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi
    test rax, rax
    jnz .done
    mov r12, [tmp_ptr]          ; handles
    mov r13, [tmp_n]
    xor r14d, r14d
.h:
    cmp r14, r13
    jae .free
    mov rcx, [r12 + r14 * 8]
    lea rdx, [guid_sfs]
    lea r8, [tmp_ptr2]
    mov rax, [bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi
    test rax, rax
    jnz .next
    mov rcx, [tmp_ptr2]         ; OpenVolume
    lea rdx, [tmp_root]
    mov rax, [rcx + 8]
    call efi
    test rax, rax
    jnz .next
    cmp qword [vol_root], 0     ; the first volume, as a fallback
    jne .test
    mov rax, [tmp_root]
    mov [vol_root], rax
.test:
    mov rcx, [tmp_root]         ; is the boot file here?
    lea rdx, [tmp_file]
    lea r8, [w_bootfile]
    mov r9d, 1                  ; read
    xor r10d, r10d
    mov rax, [rcx + 8]
    call efi
    test rax, rax
    jnz .next
    mov rcx, [tmp_file]
    mov rax, [rcx + 16]         ; Close
    call efi
    mov rax, [tmp_root]
    mov [vol_root], rax
    jmp .free
.next:
    inc r14
    jmp .h
.free:
    mov rcx, r12
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi
.done:
    POPALL
    ret

; Write the whole report to \HWPOLL.TXT (replacing it)
save:
    PUSHALL
    mov rbx, [vol_root]
    test rbx, rbx
    jz .r
    mov rcx, rbx                ; an old report: delete it first
    lea rdx, [tmp_file]
    lea r8, [w_report]
    mov r9d, 3                  ; read | write
    xor r10d, r10d
    mov rax, [rbx + 8]
    call efi
    test rax, rax
    jnz .create
    mov rcx, [tmp_file]
    mov rax, [rcx + 24]         ; Delete (also closes)
    call efi
.create:
    mov rcx, rbx
    lea rdx, [tmp_file]
    lea r8, [w_report]
    mov r9, 0x8000000000000003  ; create | read | write
    xor r10d, r10d
    mov rax, [rbx + 8]
    call efi
    test rax, rax
    jnz .r
    mov rax, [rep_len]
    mov [tmp_n], rax
    mov rcx, [tmp_file]
    lea rdx, [tmp_n]
    mov r8, [rep_buf]
    mov rax, [rcx + 40]         ; Write
    call efi
    test rax, rax
    jnz .close
    mov byte [saved_ok], 1
    mov rcx, [tmp_file]
    mov rax, [rcx + 80]         ; Flush
    call efi
.close:
    mov rcx, [tmp_file]
    mov rax, [rcx + 16]
    call efi
.r:
    POPALL
    ret

; =============================================================================
;  Firmware
; =============================================================================
sec_firmware:
    PUSHALL
    lea rsi, [s_t_firmware]
    call title
    mov rbx, [st]
    OUT 'Firmware vendor  '
    mov rsi, [rbx + 24]
    call out_w
    OUT ', revision '
    mov eax, [rbx + 32]
    call out_x
    call emit
    OUT 'UEFI version     '
    mov eax, [rbx + 8]
    shr eax, 16
    call out_dec
    mov al, '.'
    call out_c
    movzx eax, word [rbx + 8]
    xor edx, edx
    mov ecx, 10
    div ecx
    call out_dec
    test edx, edx
    jz .v
    mov al, '.'
    call out_c
    mov eax, edx
    call out_dec
.v:
    call emit
    OUT 'Configuration tables: '
    mov rax, [rbx + 104]
    call out_dec
    call emit
    mov rcx, [rbx + 104]
    mov rsi, [rbx + 112]
.ct:
    test rcx, rcx
    jz .ctd
    push rcx
    OUT '  '
    call out_guid
    OUT ' at '
    mov rax, [rsi + 16]
    call out_x
    call emit
    add rsi, 24
    pop rcx
    dec rcx
    jmp .ct
.ctd:
    POPALL
    ret

out_guid:                       ; RSI = GUID
    push rax
    push rcx
    push rdx
    mov eax, [rsi]
    mov ecx, 8
    call out_hex
    mov al, '-'
    call out_c
    movzx eax, word [rsi + 4]
    mov ecx, 4
    call out_hex
    mov al, '-'
    call out_c
    movzx eax, word [rsi + 6]
    call out_hex
    mov al, '-'
    call out_c
    xor edx, edx
.b:
    movzx eax, byte [rsi + 8 + rdx]
    mov ecx, 2
    call out_hex
    cmp edx, 1
    jne .n
    mov al, '-'
    call out_c
.n:
    inc edx
    cmp edx, 8
    jb .b
    pop rdx
    pop rcx
    pop rax
    ret

; RSI = GUID -> RAX = configuration table entry, CF=1 if missing
find_config:
    push rbx
    push rcx
    push rdi
    mov rbx, [st]
    mov rcx, [rbx + 104]
    mov rdi, [rbx + 112]
.l:
    test rcx, rcx
    jz .no
    mov rax, [rdi]
    cmp rax, [rsi]
    jne .n
    mov rax, [rdi + 8]
    cmp rax, [rsi + 8]
    jne .n
    mov rax, [rdi + 16]
    clc
    jmp .r
.n:
    add rdi, 24
    dec rcx
    jmp .l
.no:
    stc
.r:
    pop rdi
    pop rcx
    pop rbx
    ret

; =============================================================================
;  SMBIOS
; =============================================================================
sec_smbios:
    PUSHALL
    lea rsi, [s_t_smbios]
    call title
    lea rsi, [guid_smbios3]
    call find_config
    jnc .v3
    lea rsi, [guid_smbios]
    call find_config
    jnc .v2
    OUT 'No SMBIOS table.'
    call emit
    jmp .r
.v3:
    cmp dword [rax], '_SM3'
    jne .bad
    mov rdx, [rax + 16]
    mov ecx, [rax + 12]
    jmp .have
.v2:
    cmp dword [rax], '_SM_'
    jne .bad
    mov edx, [rax + 24]
    movzx ecx, word [rax + 22]
.have:
    mov [smb_base], rdx
    add rcx, rdx
    mov [smb_end], rcx
    mov rbx, rdx
.s:
    lea rax, [rbx + 4]
    cmp rax, [smb_end]
    ja .r
    movzx ecx, byte [rbx + 1]
    cmp ecx, 4
    jb .r
    cmp byte [rbx], 127
    je .r
    push rcx
    call smb_one
    pop rcx
    lea rsi, [rbx + rcx]
.z:
    cmp rsi, [smb_end]
    jae .r
    cmp word [rsi], 0
    je .zz
    inc rsi
    jmp .z
.zz:
    lea rbx, [rsi + 2]
    jmp .s
.bad:
    OUT 'SMBIOS entry point not recognised.'
    call emit
.r:
    POPALL
    ret

; ECX = offset of a string number in structure RBX -> RSI (or 0)
smb_str:
    push rax
    push rcx
    movzx eax, byte [rbx + 1]
    cmp ecx, eax
    jae .none
    movzx ecx, byte [rbx + rcx]
    test ecx, ecx
    jz .none
    movzx eax, byte [rbx + 1]
    lea rsi, [rbx + rax]
.l:
    dec ecx
    jz .found
.sk:
    cmp rsi, [smb_end]
    jae .none
    lodsb
    test al, al
    jnz .sk
    cmp byte [rsi], 0
    je .none
    jmp .l
.found:
    pop rcx
    pop rax
    ret
.none:
    xor esi, esi
    pop rcx
    pop rax
    ret

; RSI = label, ECX = string offset: "label: string" if present
smb_field:
    push rsi
    push rax
    mov rax, rsi
    call smb_str
    test rsi, rsi
    jz .r
    push rsi
    mov rsi, rax
    call out_s
    pop rsi
    mov ecx, 64
    call out_chars
    call emit
.r:
    pop rax
    pop rsi
    ret

smb_one:                        ; RBX = structure
    movzx eax, byte [rbx]
    cmp eax, 0
    je .bios
    cmp eax, 1
    je .system
    cmp eax, 2
    je .board
    cmp eax, 4
    je .cpu
    cmp eax, 16
    je .array
    cmp eax, 17
    je .dimm
    cmp eax, 22
    je .battery
    ret
.bios:
    lea rsi, [s_bios_vendor]
    mov ecx, 4
    call smb_field
    lea rsi, [s_bios_ver]
    mov ecx, 5
    call smb_field
    lea rsi, [s_bios_date]
    mov ecx, 8
    call smb_field
    ret
.system:
    lea rsi, [s_sys_maker]
    mov ecx, 4
    call smb_field
    lea rsi, [s_sys_product]
    mov ecx, 5
    call smb_str
    test rsi, rsi
    jz .s1
    push rsi
    lea rsi, [s_sys_product]
    call out_s
    pop rsi
    mov ecx, 64
    call out_chars
    call emits                  ; the model name also goes on screen
.s1:
    lea rsi, [s_sys_version]
    mov ecx, 6
    call smb_field
    lea rsi, [s_sys_sku]
    mov ecx, 0x19
    call smb_field
    lea rsi, [s_sys_family]
    mov ecx, 0x1A
    call smb_field
    ret
.board:
    lea rsi, [s_board]
    mov ecx, 5
    call smb_field
    ret
.cpu:
    lea rsi, [s_cpu_socket]
    mov ecx, 4
    call smb_field
    lea rsi, [s_cpu_ver]
    mov ecx, 0x10
    call smb_field
    cmp byte [rbx + 1], 0x18
    jb .r
    OUT 'CPU speeds (SMBIOS)  max '
    movzx eax, word [rbx + 0x14]
    call out_dec
    OUT ' MHz, current '
    movzx eax, word [rbx + 0x16]
    call out_dec
    OUT ' MHz, external clock '
    movzx eax, word [rbx + 0x12]
    call out_dec
    OUT ' MHz'
    call emit
    cmp byte [rbx + 1], 0x28
    jb .r
    OUT 'CPU cores (SMBIOS)  '
    movzx eax, byte [rbx + 0x23]
    call out_dec
    OUT ' cores, '
    movzx eax, byte [rbx + 0x24]
    call out_dec
    OUT ' enabled, '
    movzx eax, byte [rbx + 0x25]
    call out_dec
    OUT ' threads'
    call emit
.r:
    ret
.array:
    OUT 'Memory array: max capacity '
    mov eax, [rbx + 7]
    cmp eax, 0x80000000
    jne .ak
    cmp byte [rbx + 1], 0x17
    jb .ak
    mov rax, [rbx + 0x0F]       ; extended, in bytes
    call out_size
    jmp .ad
.ak:
    shl rax, 10
    call out_size
.ad:
    OUT ', '
    movzx eax, word [rbx + 0x0D]
    call out_dec
    OUT ' slots'
    call emit
    ret
.dimm:
    OUT 'Memory module '
    mov ecx, 0x10
    call smb_str
    test rsi, rsi
    jz .d0
    mov ecx, 32
    call out_chars
.d0:
    OUT ': '
    movzx eax, word [rbx + 0x0C]
    test eax, eax
    jz .empty
    cmp eax, 0xFFFF
    je .unk
    cmp eax, 0x7FFF
    jne .dsz
    mov eax, [rbx + 0x1C]       ; extended size in MB
    shl rax, 20
    jmp .dshow
.dsz:
    test eax, 0x8000            ; KB units
    jz .dmb
    and eax, 0x7FFF
    shl rax, 10
    jmp .dshow
.dmb:
    shl rax, 20
.dshow:
    add [mem_smbios], rax
    call out_size
    OUT ', type '
    movzx eax, byte [rbx + 0x12]
    lea rsi, [memtypes]
    call lookup
    OUT ', '
    movzx eax, word [rbx + 0x15]
    call out_dec
    OUT ' MT/s'
    cmp byte [rbx + 1], 0x22
    jb .dpart
    OUT ' (running at '
    movzx eax, word [rbx + 0x20]
    call out_dec
    OUT ')'
    cmp byte [rbx + 1], 0x1C
    jb .dpart
    OUT ', rank '
    movzx eax, byte [rbx + 0x1B]
    and eax, 15
    call out_dec
    OUT ', width '
    movzx eax, word [rbx + 0x0A]
    call out_dec
    OUT ' bit'
.dpart:
    lea rsi, [s_by]
    call out_s
    mov ecx, 0x17
    call smb_str
    test rsi, rsi
    jz .dp2
    mov ecx, 24
    call out_chars
.dp2:
    mov al, ' '
    call out_c
    mov ecx, 0x1A
    call smb_str
    test rsi, rsi
    jz .demit
    mov ecx, 32
    call out_chars
.demit:
    call emits
    ret
.empty:
    OUT 'empty'
    call emit
    ret
.unk:
    OUT 'unknown size'
    call emit
    ret
.battery:
    lea rsi, [s_battery]
    mov ecx, 5
    call smb_field
    ret

; EAX = index into a list of zero-terminated names at RSI (ends with an
; empty name): print it, or the number
lookup:
    push rax
    push rcx
    push rsi
    mov ecx, eax
.l:
    cmp byte [rsi], 0
    je .num
    test ecx, ecx
    jz .found
.sk:
    lodsb
    test al, al
    jnz .sk
    dec ecx
    jmp .l
.found:
    call out_s
    jmp .r
.num:
    pop rsi
    pop rcx
    pop rax
    push rax
    push rcx
    push rsi
    call out_dec
.r:
    pop rsi
    pop rcx
    pop rax
    ret

; =============================================================================
;  CPU
; =============================================================================
%macro CPUID2 2                 ; leaf, subleaf -> EAX..EDX
    mov eax, %1
    mov ecx, %2
    cpuid
%endmacro

sec_cpu:
    PUSHALL
    lea rsi, [s_t_cpu]
    call title
    CPUID2 0, 0                 ; vendor
    mov [cpu_max], eax
    mov [vendor], ebx
    mov [vendor + 4], edx
    mov [vendor + 8], ecx
    CPUID2 0x80000000, 0
    mov [cpu_xmax], eax
    OUT 'Vendor     '
    lea rsi, [vendor]
    call out_s
    call emit
    cmp dword [cpu_xmax], 0x80000004
    jb .nobrand
    lea rdi, [brand]
    mov esi, 0x80000002
.br:
    mov eax, esi
    xor ecx, ecx
    cpuid
    mov [rdi], eax
    mov [rdi + 4], ebx
    mov [rdi + 8], ecx
    mov [rdi + 12], edx
    add rdi, 16
    inc esi
    cmp esi, 0x80000004
    jbe .br
    lea rsi, [brand]
.bsp:
    cmp byte [rsi], ' '
    jne .bname
    inc rsi
    jmp .bsp
.bname:
    mov [brand_p], rsi
    OUT 'CPU        '
    call out_s
    call emits
.nobrand:
    CPUID2 1, 0
    mov [f1_eax], eax
    mov [f1_ebx], ebx
    mov [f1_ecx], ecx
    mov [f1_edx], edx
    OUT 'Signature  family '
    mov eax, [f1_eax]           ; display family/model
    mov ecx, eax
    shr ecx, 8
    and ecx, 15
    mov edx, eax
    shr edx, 20
    and edx, 0xFF
    cmp ecx, 15
    jne .fam
    add ecx, edx
.fam:
    mov eax, ecx
    call out_dec
    OUT ', model '
    mov eax, [f1_eax]
    mov ecx, eax
    shr ecx, 4
    and ecx, 15
    mov edx, eax
    shr edx, 12
    and edx, 0xF0
    or ecx, edx
    mov eax, ecx
    mov ecx, 2
    OUT '0x'
    call out_hex
    OUT ', stepping '
    mov eax, [f1_eax]
    and eax, 15
    call out_dec
    call emit
    test dword [f1_ecx], 1 << 31
    jz .nohv
    mov byte [hypervisor], 1
    OUT 'Running under a hypervisor (virtual machine).'
    call emits
.nohv:
    mov dword [f7_ebx], 0
    mov dword [f7_ecx], 0
    mov dword [f7_edx], 0
    cmp dword [cpu_max], 7
    jb .no7
    CPUID2 7, 0
    mov [f7_ebx], ebx
    mov [f7_ecx], ecx
    mov [f7_edx], edx
    CPUID2 7, 1
    mov [f71_eax], eax
.no7:
    CPUID2 0x80000001, 0
    mov [x1_ecx], ecx
    mov [x1_edx], edx
    mov dword [x7_edx], 0
    cmp dword [cpu_xmax], 0x80000007
    jb .nox7
    CPUID2 0x80000007, 0
    mov [x7_edx], edx
.nox7:
    ; features
    OUT 'Features   '
    lea rbx, [features]
.feat:
    movzx eax, byte [rbx]       ; register selector, 0xFF = end
    cmp eax, 0xFF
    je .feat_done
    lea rsi, [feat_regs]
    mov eax, [rsi + rax * 4]    ; RVA of the register copy
    lea rsi, [start - 8]        ; program base (the header is 8 bytes)
    mov eax, [rsi + rax]
    movzx ecx, byte [rbx + 1]
    bt eax, ecx
    jnc .fnext
    lea rsi, [rbx + 2]
    call out_s
    mov al, ' '
    call out_c
    cmp dword [lpos], 100
    jb .fnext
    call emit
    OUT '           '
.fnext:
    lea rsi, [rbx + 2]          ; skip to the next entry
.fz:
    lodsb
    test al, al
    jnz .fz
    mov rbx, rsi
    jmp .feat
.feat_done:
    call emit
    ; the ones that matter for inference, on screen
    OUT 'Vector     '
    test dword [f1_ecx], 1 << 28
    jz .v1
    OUT 'AVX '
.v1:
    test dword [f7_ebx], 1 << 5
    jz .v2
    OUT 'AVX2 '
    mov byte [has_avx2], 1
.v2:
    test dword [f1_ecx], 1 << 12
    jz .v3
    OUT 'FMA '
    mov byte [has_fma], 1
.v3:
    test dword [f1_ecx], 1 << 29
    jz .v4
    OUT 'F16C '
.v4:
    test dword [f7_ebx], 1 << 16
    jz .v5
    OUT 'AVX-512F '
.v5:
    test dword [f7_ecx], 1 << 11
    jz .v6
    OUT 'AVX512-VNNI '
.v6:
    test dword [f71_eax], 1 << 4
    jz .v7
    OUT 'AVX-VNNI '
.v7:
    test dword [f7_edx], 1 << 24
    jz .v8
    OUT 'AMX '
.v8:
    test dword [x7_edx], 1 << 8
    jz .v9
    OUT '(invariant TSC)'
.v9:
    call emits
    test dword [f1_ecx], 1 << 28
    jz .noavx
    mov byte [has_avx], 1
.noavx:
    ; caches (leaf 4)
    cmp dword [cpu_max], 4
    jb .nocache
    xor r12d, r12d
.cache:
    mov eax, 4
    mov ecx, r12d
    cpuid
    mov r8d, eax
    and eax, 31
    jz .nocache
    OUT 'Cache      L'
    mov eax, r8d
    shr eax, 5
    and eax, 7
    call out_dec
    mov al, ' '
    call out_c
    mov eax, r8d
    and eax, 31
    lea rsi, [cachetypes]
    call lookup
    OUT ' '
    mov r9d, ebx                ; size = ways * partitions * line * sets
    shr r9d, 22
    inc r9d
    mov r10d, ebx
    shr r10d, 12
    and r10d, 0x3FF
    inc r10d
    mov r11d, ebx
    and r11d, 0xFFF
    inc r11d
    inc ecx
    mov eax, r9d
    imul eax, r10d
    imul eax, r11d
    imul rax, rcx
    call out_size
    OUT ', '
    mov eax, r9d
    call out_dec
    OUT '-way, '
    mov eax, r11d
    call out_dec
    OUT ' B lines, shared by '
    mov eax, r8d
    shr eax, 14
    and eax, 0xFFF
    inc eax
    call out_dec
    OUT ' threads'
    call emit
    inc r12d
    cmp r12d, 16
    jb .cache
.nocache:
    ; topology (leaf 0xB)
    mov dword [threads_core], 1
    mov dword [threads_pkg], 1
    cmp dword [cpu_max], 0xB
    jb .notopo
    xor r12d, r12d
.topo:
    mov eax, 0xB
    mov ecx, r12d
    cpuid
    mov edx, ecx
    shr edx, 8
    and edx, 0xFF
    jz .topo_done
    and ebx, 0xFFFF
    cmp edx, 1
    jne .t2
    mov [threads_core], ebx
.t2:
    cmp edx, 2
    jne .t3
    mov [threads_pkg], ebx
.t3:
    inc r12d
    cmp r12d, 8
    jb .topo
.topo_done:
    OUT 'Topology   '
    mov eax, [threads_pkg]
    xor edx, edx
    mov ecx, [threads_core]
    test ecx, ecx
    jz .notopo
    div ecx
    call out_dec
    OUT ' cores x '
    mov eax, [threads_core]
    call out_dec
    OUT ' threads = '
    mov eax, [threads_pkg]
    call out_dec
    OUT ' logical processors (per package)'
    call emits
.notopo:
    ; frequencies
    cmp dword [cpu_max], 0x15
    jb .no15
    CPUID2 0x15, 0
    test eax, eax
    jz .no15
    test ebx, ebx
    jz .no15
    OUT 'TSC ratio  '
    push rcx
    push rax
    mov eax, ebx
    call out_dec
    mov al, '/'
    call out_c
    pop rax
    call out_dec
    OUT ', crystal '
    pop rax
    call out_dec
    OUT ' Hz'
    call emit
.no15:
    cmp dword [cpu_max], 0x16
    jb .no16
    CPUID2 0x16, 0
    test eax, eax
    jz .no16
    mov [mhz_base], eax
    mov [mhz_max], ebx
    OUT 'Frequency  base '
    call out_dec
    OUT ' MHz, max (turbo) '
    mov eax, [mhz_max]
    call out_dec
    OUT ' MHz, bus '
    mov eax, ecx
    call out_dec
    OUT ' MHz (CPUID 0x16)'
    call emits
.no16:
    call measure_tsc
    OUT 'TSC        '
    mov rax, [tsc_hz]
    xor edx, edx
    mov ecx, 1000000
    div rcx
    call out_dec
    OUT ' MHz (measured against the firmware timer)'
    call emits
    ; raw CPUID dump
    call emit
    OUT 'Raw CPUID (leaf.subleaf: eax ebx ecx edx):'
    call emit
    xor r12d, r12d
.raw:
    cmp r12d, [cpu_max]
    ja .rawx
    call cpuid_leaf
    inc r12d
    jmp .raw
.rawx:
    mov r12d, 0x80000000
.rawx2:
    cmp r12d, [cpu_xmax]
    ja .rawdone
    cmp r12d, 0x80000020
    ja .rawdone
    call cpuid_leaf
    inc r12d
    jmp .rawx2
.rawdone:
    POPALL
    ret

; R12D = leaf: print it (with subleaves for the leaves that have them)
cpuid_leaf:
    push r13
    xor r13d, r13d
    mov r14d, 1
    mov eax, r12d
    cmp eax, 4
    je .multi
    cmp eax, 7
    je .multi
    cmp eax, 0xB
    je .multi
    cmp eax, 0xD
    je .multi
    cmp eax, 0xF
    je .multi
    cmp eax, 0x10
    je .multi
    cmp eax, 0x12
    je .multi
    cmp eax, 0x14
    je .multi
    cmp eax, 0x17
    je .multi
    cmp eax, 0x18
    je .multi
    cmp eax, 0x1F
    je .multi
    jmp .l
.multi:
    mov r14d, 32
.l:
    mov eax, r12d
    mov ecx, r13d
    cpuid
    test r13d, r13d             ; subleaves: only those with something in them
    jz .show
    cmp r12d, 0xB
    je .topo
    cmp r12d, 0x1F
    jne .any
.topo:
    test ecx, 0xFF00            ; level type 0: no more levels
    jnz .show
    jmp .next
.any:
    mov r8d, eax
    or r8d, ebx
    or r8d, ecx
    or r8d, edx
    jz .next
.show:
    push rdx
    push rcx
    push rbx
    push rax
    OUT '  '
    mov eax, r12d
    mov ecx, 8
    call out_hex
    mov al, '.'
    call out_c
    mov eax, r13d
    mov ecx, 2
    call out_hex
    mov al, ':'
    call out_c
    mov r8d, 4
.reg:
    mov al, ' '
    call out_c
    pop rax
    mov ecx, 8
    call out_hex
    dec r8d
    jnz .reg
    call emit
.next:
    inc r13d
    cmp r13d, r14d
    jb .l
    pop r13
    ret

; tsc_hz = TSC ticks per second, timed against a 250 ms firmware stall
measure_tsc:
    PUSHALL
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    mov ecx, 250000
    mov rax, [bs]
    mov rax, [rax + BS_STALL]
    call efi
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12
    shl rax, 2
    mov [tsc_hz], rax
    POPALL
    ret

; =============================================================================
;  Control registers and model-specific registers
; =============================================================================
sec_cregs:
    PUSHALL
    lea rsi, [s_t_cregs]
    call title
    OUT 'CR0 '
    mov rax, cr0
    call out_x
    OUT '  CR4 '
    mov rax, cr4
    mov [cr4_before], rax
    call out_x
    OUT '  EFER '
    mov ecx, 0xC0000080
    rdmsr
    shl rdx, 32
    or rax, rdx
    call out_x
    call emit
    cmp byte [has_avx], 0
    je .noavx
    test dword [f1_ecx], 1 << 26    ; XSAVE
    jz .noavx
    mov rax, cr4
    test eax, 1 << 18
    jnz .xcr
    or eax, 1 << 18             ; OSXSAVE, so XGETBV/XSETBV work
    mov cr4, rax
    OUT 'CR4.OSXSAVE was off: turned on.'
    call emit
.xcr:
    xor ecx, ecx
    xgetbv
    mov [xcr0_before], eax
    OUT 'XCR0 '
    call out_x
    mov ecx, eax
    and ecx, 7
    cmp ecx, 7
    je .on
    or eax, 7                   ; x87 + SSE + AVX state
    xor edx, edx
    xor ecx, ecx
    xsetbv
    OUT ' -> AVX state turned on'
.on:
    call emit
    mov byte [avx_on], 1
    OUT 'AVX instructions are usable (CR4.OSXSAVE and XCR0 set).'
    call emits
.noavx:
    ; Intel power/turbo registers (not in a virtual machine: they may not exist)
    cmp dword [vendor], 'Genu'
    jne .r
    cmp byte [hypervisor], 0
    jne .r
    lea rbx, [msr_list]
.m:
    mov ecx, [rbx]
    test ecx, ecx
    jz .decode
    OUT 'MSR '
    mov eax, ecx
    mov ecx, 3
    call out_hex
    mov al, ' '
    call out_c
    lea rsi, [rbx + 4]
    call out_s
    mov ecx, 34
    call out_pad
    mov ecx, [rbx]
    rdmsr
    shl rdx, 32
    or rax, rdx
    mov ecx, [rbx]
    cmp ecx, 0xCE
    jne .m1
    mov [msr_platform], rax
.m1:
    cmp ecx, 0x198
    jne .m2
    mov [msr_perfstat], rax
.m2:
    cmp ecx, 0x1AD
    jne .m3
    mov [msr_turbo], rax
.m3:
    cmp ecx, 0x1A0
    jne .m4
    mov [msr_misc], rax
.m4:
    mov ecx, 16
    call out_hex
    call emit
    lea rsi, [rbx + 4]
.mz:
    lodsb
    test al, al
    jnz .mz
    mov rbx, rsi
    jmp .m
.decode:
    OUT 'Ratios     max non-turbo '
    mov rax, [msr_platform]
    shr rax, 8
    and eax, 0xFF
    imul eax, 100
    call out_dec
    OUT ' MHz, now '
    mov rax, [msr_perfstat]
    shr rax, 8
    and eax, 0xFF
    imul eax, 100
    call out_dec
    OUT ' MHz, 1-core turbo '
    mov rax, [msr_turbo]
    and eax, 0xFF
    imul eax, 100
    call out_dec
    OUT ' MHz, all-core turbo '
    mov rax, [msr_turbo]        ; the group for the most cores that is set
    mov ecx, 7
.tc:
    mov rdx, rax
    shl ecx, 3
    shr rdx, cl
    shr ecx, 3
    and edx, 0xFF
    jnz .tg
    dec ecx
    jns .tc
.tg:
    imul eax, edx, 100
    call out_dec
    OUT ' MHz'
    call emits
    OUT 'Turbo      '
    mov rax, [msr_misc]
    bt rax, 38
    jc .toff
    OUT 'allowed (IA32_MISC_ENABLE bit 38 clear)'
    jmp .te
.toff:
    OUT 'disabled by the firmware (IA32_MISC_ENABLE bit 38 set)'
.te:
    call emits
.r:
    POPALL
    ret

; =============================================================================
;  Memory map
; =============================================================================
sec_memmap:
    PUSHALL
    lea rsi, [s_t_memmap]
    call title
    mov qword [mm_size], 0
    lea rcx, [mm_size]          ; how big?
    xor edx, edx
    lea r8, [mm_key]
    lea r9, [mm_dsize]
    lea r10, [mm_dver]
    mov rax, [bs]
    mov rax, [rax + BS_GET_MEMMAP]
    call efi
    mov rcx, [mm_size]
    add rcx, 8192
    mov [mm_alloc], rcx
    call alloc_pages
    test rax, rax
    jz .fail
    mov [mm_buf], rax
    mov rax, [mm_alloc]
    mov [mm_size], rax
    lea rcx, [mm_size]
    mov rdx, [mm_buf]
    lea r8, [mm_key]
    lea r9, [mm_dsize]
    lea r10, [mm_dver]
    mov rax, [bs]
    mov rax, [rax + BS_GET_MEMMAP]
    call efi
    test rax, rax
    jnz .fail_free
    lea rdi, [mm_types]         ; pages per type
    xor eax, eax
    mov ecx, 16
    rep stosq
    mov qword [mm_biggest], 0
    mov qword [mm_biggest_at], 0
    OUT 'Type                 Start               Pages      Size      Attributes'
    call emit
    mov rbx, [mm_buf]
    mov r12, [mm_buf]
    add r12, [mm_size]
.d:
    cmp rbx, r12
    jae .sum
    mov eax, [rbx]
    cmp eax, 15
    jbe .tok
    mov eax, 15
.tok:
    mov rdx, [rbx + 24]
    lea rsi, [mm_types]
    add [rsi + rax * 8], rdx
    cmp eax, 7                  ; conventional: track the biggest piece
    jne .row
    cmp rdx, [mm_biggest]
    jbe .row
    mov [mm_biggest], rdx
    mov rcx, [rbx + 8]
    mov [mm_biggest_at], rcx
.row:
    mov eax, [rbx]
    lea rsi, [mmtypes]
    call lookup
    mov ecx, 21
    call out_pad
    mov rax, [rbx + 8]
    mov ecx, 16
    OUT '0x'
    call out_hex
    mov ecx, 41
    call out_pad
    mov rax, [rbx + 24]
    call out_dec
    mov ecx, 52
    call out_pad
    mov rax, [rbx + 24]
    shl rax, 12
    call out_size
    mov ecx, 62
    call out_pad
    mov rax, [rbx + 32]
    mov ecx, 16
    call out_hex
    call emit
    add rbx, [mm_dsize]
    jmp .d
.sum:
    call emit
    OUT 'Totals by type:'
    call emit
    xor r13d, r13d
.t:
    lea rsi, [mm_types]
    mov rax, [rsi + r13 * 8]
    test rax, rax
    jz .tn
    OUT '  '
    mov eax, r13d
    lea rsi, [mmtypes]
    call lookup
    mov ecx, 24
    call out_pad
    lea rsi, [mm_types]
    mov rax, [rsi + r13 * 8]
    shl rax, 12
    call out_size
    call emit
.tn:
    inc r13d
    cmp r13d, 16
    jb .t
    ; RAM = everything but reserved, unusable and I/O
    lea rsi, [mm_types]
    xor eax, eax
    mov ecx, 1
.ram:
    cmp ecx, 8
    je .rn
    cmp ecx, 11
    je .rn
    cmp ecx, 12
    je .rn
    cmp ecx, 13
    je .rn
    add rax, [rsi + rcx * 8]
.rn:
    inc ecx
    cmp ecx, 16
    jb .ram
    shl rax, 12
    mov [ram_total], rax
    mov rax, [rsi + 7 * 8]
    shl rax, 12
    mov [ram_free], rax
    call emit
    OUT 'RAM        '
    mov rax, [ram_total]
    call out_size
    OUT ' seen by the firmware, '
    mov rax, [ram_free]
    call out_size
    OUT ' free now'
    call emits
    OUT 'Largest free piece  '
    mov rax, [mm_biggest]
    shl rax, 12
    call out_size
    OUT ' at '
    mov rax, [mm_biggest_at]
    call out_x
    call emits
.fail_free:
    mov rax, [mm_buf]
    mov rcx, [mm_alloc]
    call free_pages
.fail:
    POPALL
    ret

; =============================================================================
;  ACPI
; =============================================================================
sec_acpi:
    PUSHALL
    lea rsi, [s_t_acpi]
    call title
    lea rsi, [guid_acpi20]
    call find_config
    jnc .rsdp
    lea rsi, [guid_acpi10]
    call find_config
    jnc .rsdp
    OUT 'No ACPI tables.'
    call emit
    jmp .r
.rsdp:
    mov r12, rax
    mov r13d, 4
    mov eax, [r12 + 16]         ; RSDT
    mov r14, rax
    cmp byte [r12 + 15], 2
    jb .root
    mov rax, [r12 + 24]         ; XSDT
    test rax, rax
    jz .root
    mov r14, rax
    mov r13d, 8
.root:
    OUT 'Root table '
    lea rsi, [r14]
    mov ecx, 4
    call out_chars
    OUT ' at '
    mov rax, r14
    call out_x
    call emit
    mov ecx, [r14 + 4]
    sub ecx, 36
    lea rbx, [r14 + 36]
    lea r15, [rbx + rcx]
.e:
    cmp rbx, r15
    jae .r
    mov eax, [rbx]
    cmp r13d, 8
    jne .e4
    mov rax, [rbx]
.e4:
    test rax, rax
    jz .en
    mov rdx, rax
    OUT '  '
    mov rsi, rdx
    mov ecx, 4
    call out_chars
    OUT '  rev '
    movzx eax, byte [rdx + 8]
    call out_dec
    OUT '  len '
    mov eax, [rdx + 4]
    call out_dec
    OUT '  OEM '
    lea rsi, [rdx + 10]
    mov ecx, 6
    call out_chars
    mov al, ' '
    call out_c
    lea rsi, [rdx + 16]
    mov ecx, 8
    call out_chars
    OUT '  at '
    mov rax, rdx
    call out_x
    call emit
    mov eax, [rdx]
    cmp eax, 'APIC'
    jne .n1
    call acpi_madt
.n1:
    cmp eax, 'MCFG'
    jne .n2
    call acpi_mcfg
.n2:
    cmp eax, 'DMAR'
    jne .n3
    OUT '        DMAR: an Intel IOMMU (VT-d) is present'
    call emit
.n3:
    cmp eax, 'FACP'
    jne .en
    OUT '        preferred power profile '
    movzx eax, byte [rdx + 45]
    lea rsi, [pmprofiles]
    call lookup
    call emit
.en:
    add rbx, r13
    jmp .e
.r:
    POPALL
    ret

acpi_madt:                      ; RDX = MADT
    push rax
    push rbx
    push rcx
    push rsi
    xor r8d, r8d                ; enabled processors
    xor r9d, r9d                ; IO APICs
    xor r10d, r10d              ; all processor entries
    mov ecx, [rdx + 4]
    lea rsi, [rdx + 44]
    lea rcx, [rdx + rcx]
.l:
    lea rax, [rsi + 2]
    cmp rax, rcx
    ja .d
    movzx eax, byte [rsi]
    movzx ebx, byte [rsi + 1]
    test ebx, ebx
    jz .d
    cmp eax, 0                  ; local APIC
    jne .x2
    inc r10d
    test byte [rsi + 4], 1
    jz .n
    inc r8d
    jmp .n
.x2:
    cmp eax, 9                  ; x2APIC
    jne .io
    inc r10d
    test byte [rsi + 8], 1
    jz .n
    inc r8d
    jmp .n
.io:
    cmp eax, 1
    jne .n
    inc r9d
.n:
    add rsi, rbx
    jmp .l
.d:
    mov [madt_cpus], r8d
    OUT '        local APIC at '
    mov eax, [rdx + 36]
    call out_x
    OUT ', '
    mov eax, r8d
    call out_dec
    OUT ' processors enabled (of '
    mov eax, r10d
    call out_dec
    OUT ' listed), '
    mov eax, r9d
    call out_dec
    OUT ' IO APIC(s)'
    call emit
    pop rsi
    pop rcx
    pop rbx
    pop rax
    ret

acpi_mcfg:                      ; RDX = MCFG
    push rax
    push rcx
    push rsi
    mov ecx, [rdx + 4]
    lea rsi, [rdx + 44]
    lea rcx, [rdx + rcx]
.l:
    lea rax, [rsi + 16]
    cmp rax, rcx
    ja .d
    OUT '        PCIe config space (ECAM) at '
    mov rax, [rsi]
    call out_x
    OUT ', segment '
    movzx eax, word [rsi + 8]
    call out_dec
    OUT ', buses '
    movzx eax, byte [rsi + 10]
    call out_dec
    mov al, '-'
    call out_c
    movzx eax, byte [rsi + 11]
    call out_dec
    call emit
    add rsi, 16
    jmp .l
.d:
    pop rsi
    pop rcx
    pop rax
    ret

; =============================================================================
;  PCI (configuration space through ports 0xCF8 / 0xCFC: reads only, except
;  sizing the NVIDIA GPU's BARs while its decoding is briefly off)
; =============================================================================
cfg_addr:                       ; EBX = bus:dev:fn << 8, ECX = offset
    push rax
    push rdx
    mov eax, ebx
    or eax, ecx
    and eax, ~3
    or eax, 0x80000000
    mov dx, 0xCF8
    out dx, eax
    pop rdx
    pop rax
    ret
cfg_rd:                         ; -> EAX (32 bits at ECX, aligned)
    push rdx
    call cfg_addr
    mov dx, 0xCFC
    in eax, dx
    pop rdx
    ret
cfg_wr:                         ; EAX -> 32 bits at ECX
    push rdx
    call cfg_addr
    mov dx, 0xCFC
    out dx, eax
    pop rdx
    ret

sec_pci:
    PUSHALL
    lea rsi, [s_t_pci]
    call title
    OUT 'Bus:Dv.F  Vendor:Device  Subsystem  Class   Rev  Notes'
    call emit
    xor r12d, r12d              ; bus
.bus:
    xor r13d, r13d              ; device
.dev:
    xor r14d, r14d              ; function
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
    call pci_dev
    inc dword [pci_count]
    test r14d, r14d             ; function 0 tells whether there are more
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
    call emit
    OUT 'PCI functions found: '
    mov eax, [pci_count]
    call out_dec
    call emit
    cmp byte [gpu_found], 0
    jne .r
    mov dword [line_color], 0xFF9966
    OUT 'NVIDIA GPU   not visible on the PCI bus (switched off by the firmware?)'
    call emits
.r:
    POPALL
    ret

; EBX = function address: one row, then capabilities
pci_dev:
    PUSHALL
    mov ecx, 0
    call cfg_rd
    mov [pd_id], eax
    mov ecx, 8
    call cfg_rd
    mov [pd_class], eax
    mov ecx, 0x0C
    call cfg_rd
    mov [pd_hdr], eax
    mov ecx, 0x2C
    call cfg_rd
    mov [pd_subsys], eax
    mov ecx, 4
    call cfg_rd
    mov [pd_cmd], eax
    mov eax, ebx                ; bus:dev.fn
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
    mov ecx, 10
    call out_pad
    movzx eax, word [pd_id]
    mov ecx, 4
    call out_hex
    mov al, ':'
    call out_c
    movzx eax, word [pd_id + 2]
    call out_hex
    mov ecx, 25
    call out_pad
    mov eax, [pd_subsys]
    mov ecx, 8
    test byte [pd_hdr + 2], 0x7F    ; bridges have no subsystem here
    jz .sub
    xor eax, eax
.sub:
    call out_hex
    mov ecx, 36
    call out_pad
    mov eax, [pd_class]
    shr eax, 8
    mov ecx, 6
    call out_hex
    mov ecx, 44
    call out_pad
    movzx eax, byte [pd_class]
    mov ecx, 2
    call out_hex
    mov ecx, 49
    call out_pad
    mov eax, [pd_class]         ; a few classes named
    shr eax, 16
    lea rsi, [pci_classes]
.cn:
    movzx ecx, word [rsi]
    cmp ecx, 0xFFFF
    je .cnd
    cmp ecx, eax
    je .cname
    add rsi, 2
.cz:
    inc rsi
    cmp byte [rsi - 1], 0
    jne .cz
    jmp .cn
.cname:
    add rsi, 2
    call out_s
.cnd:
    cmp word [pd_id], 0x10DE
    jne .row
    OUT ' NVIDIA'
.row:
    call emit
    ; BARs (normal devices only)
    test byte [pd_hdr + 2], 0x7F
    jnz .caps
    OUT '            BARs:'
    mov ecx, 0x10
.bar:
    call cfg_rd
    push rax
    mov al, ' '
    call out_c
    pop rax
    push rcx
    mov ecx, 8
    call out_hex
    pop rcx
    add ecx, 4
    cmp ecx, 0x28
    jb .bar
    OUT '  cmd '
    movzx eax, word [pd_cmd]
    mov ecx, 4
    call out_hex
    OUT '  irq '
    mov ecx, 0x3C
    call cfg_rd
    movzx eax, al
    call out_dec
    call emit
.caps:
    call pci_caps
    cmp word [pd_id], 0x10DE
    jne .r
    mov eax, [pd_class]
    shr eax, 24
    cmp eax, 3                  ; display controller
    jne .r
    call nv_gpu
.r:
    POPALL
    ret

; capability list of the function at EBX
pci_caps:
    PUSHALL
    movzx eax, word [pd_cmd + 2]    ; status: has a list?
    test eax, 0x10
    jz .r
    mov ecx, 0x34
    call cfg_rd
    movzx r12d, al
    and r12d, 0xFC
    xor r13d, r13d              ; loop guard
.l:
    test r12d, r12d
    jz .r
    inc r13d
    cmp r13d, 48
    ja .r
    mov ecx, r12d
    call cfg_rd
    mov r14d, eax
    movzx eax, al               ; capability ID
    cmp eax, 0x01
    je .pm
    cmp eax, 0x10
    je .pcie
    cmp eax, 0x05
    je .msi
    cmp eax, 0x11
    je .msix
    jmp .next
.pm:
    OUT '            power: D'
    lea ecx, [r12d + 4]
    call cfg_rd
    and eax, 3
    mov [pd_dstate], al
    call out_dec
    call emit
    jmp .next
.msi:
    OUT '            MSI'
    call emit
    jmp .next
.msix:
    OUT '            MSI-X, '
    mov eax, r14d
    shr eax, 16
    and eax, 0x7FF
    inc eax
    call out_dec
    OUT ' vectors'
    call emit
    jmp .next
.pcie:
    OUT '            PCIe '
    mov eax, r14d
    shr eax, 20
    and eax, 15
    lea rsi, [pcie_types]
    call lookup
    mov eax, r14d
    shr eax, 20
    and eax, 15
    cmp eax, 9                  ; integrated endpoint: no link
    jne .link
    call emit
    jmp .next
.link:
    OUT ', link '
    lea ecx, [r12d + 0x0C]      ; link capabilities
    call cfg_rd
    mov r8d, eax
    lea ecx, [r12d + 0x10]      ; link status (upper half)
    call cfg_rd
    shr eax, 16
    mov r9d, eax
    mov eax, r9d                ; now: speed, width
    and eax, 15
    call pcie_speed
    OUT ' x'
    mov eax, r9d
    shr eax, 4
    and eax, 63
    mov [pd_lw], al
    call out_dec
    OUT ' (can do '
    mov eax, r8d
    and eax, 15
    call pcie_speed
    OUT ' x'
    mov eax, r8d
    shr eax, 4
    and eax, 63
    call out_dec
    OUT ')'
    call emit
.next:
    mov eax, r14d
    shr eax, 8
    movzx r12d, al
    and r12d, 0xFC
    jmp .l
.r:
    POPALL
    ret

pcie_speed:                     ; EAX = 1..6
    push rsi
    lea rsi, [pcie_speeds]
    call lookup
    pop rsi
    ret

; The NVIDIA GPU at EBX: chip ID from its registers, BAR sizes
nv_gpu:
    PUSHALL
    mov byte [gpu_found], 1
    mov dword [line_color], 0x76D7C4
    OUT 'NVIDIA GPU   '
    movzx eax, word [pd_id + 2]
    OUT 'device 10DE:'
    mov ecx, 4
    call out_hex
    OUT ' at '
    mov eax, ebx
    shr eax, 16
    mov ecx, 2
    call out_hex
    OUT ':00.0, power state D'
    movzx eax, byte [pd_dstate]
    call out_dec
    OUT ', PCIe x'
    movzx eax, byte [pd_lw]
    call out_dec
    call emits
    ; does the firmware show the screen through it? Then leave it alone.
    mov ecx, 0x14
    call cfg_rd
    mov r12d, eax
    and r12d, ~15
    mov rax, [gop_fb]
    test rax, rax
    jz .size
    ; BAR sizing would blank a screen it drives: skip if the frame buffer
    ; lies in its 64-bit prefetchable BAR (BAR1)
    mov ecx, 0x18
    call cfg_rd
    shl rax, 32
    mov eax, r12d
    mov rcx, [gop_fb]
    cmp rcx, rax
    jb .size
    add rax, 0x40000000
    cmp rcx, rax
    jae .size
    OUT '             it drives the firmware screen: BARs not sized'
    call emit
    jmp .regs
.size:
    mov ecx, 4                  ; decoding off while sizing
    call cfg_rd
    mov r13d, eax
    and eax, ~3
    call cfg_wr
    mov ecx, 0x10
    xor r14d, r14d              ; BAR index
.b:
    call cfg_rd
    mov r8d, eax                ; original
    mov eax, -1
    call cfg_wr
    call cfg_rd
    mov r9d, eax                ; size mask
    mov eax, r8d
    call cfg_wr
    test r8d, r8d
    jnz .bshow
    test r9d, r9d
    jz .bnext
.bshow:
    mov r10d, 0                 ; upper half for 64-bit BARs
    mov r11d, -1
    test r8d, 1
    jnz .io
    mov eax, r8d
    shr eax, 1
    and eax, 3
    cmp eax, 2
    jne .b32
    add ecx, 4
    call cfg_rd
    mov r10d, eax
    mov eax, -1
    call cfg_wr
    call cfg_rd
    mov r11d, eax
    mov eax, r10d
    call cfg_wr
.b32:
    OUT '             BAR'
    mov eax, r14d
    call out_dec
    OUT ' at '
    mov eax, r10d
    shl rax, 32
    mov edx, r8d
    and edx, ~15
    or rax, rdx
    call out_x
    OUT ', size '
    mov eax, r11d               ; size = ~mask + 1 over 64 bits
    shl rax, 32
    mov edx, r9d
    and edx, ~15
    or rax, rdx
    not rax
    inc rax
    call out_size
    test r8d, 8
    jz .bp
    OUT ' (prefetchable)'
.bp:
    call emit
    jmp .bnext
.io:
    OUT '             BAR'
    mov eax, r14d
    call out_dec
    OUT ' I/O ports at '
    mov eax, r8d
    and eax, ~3
    call out_x
    call emit
.bnext:
    add ecx, 4
    inc r14d
    cmp ecx, 0x28
    jb .b
    mov ecx, 4
    mov eax, r13d
    call cfg_wr
.regs:
    ; chip ID: NV_PMC_BOOT_0 (BAR0 + 0) and NV_PMC_BOOT_42 (BAR0 + 0xA00)
    cmp byte [pd_dstate], 0
    jne .off
    test r13d, 2
    jz .off
    test r12d, r12d
    jz .off
    mov eax, r12d
    mov edx, [rax]
    mov r8d, [rax + 0xA00]
    OUT '             PMC_BOOT_0 '
    mov eax, edx
    mov ecx, 8
    call out_hex
    OUT ', PMC_BOOT_42 '
    mov eax, r8d
    call out_hex
    mov eax, r8d
    and eax, 0xFFFFF000
    cmp eax, 0xBAD0A000
    jne .chip
    OUT ' -> register error: the GPU is clock-gated or in a low-power state'
    call emits
    jmp .r
.chip:
    OUT ' -> chip '
    mov eax, r8d                ; architecture + implementation
    shr eax, 20
    and eax, 0x1FF
    mov ecx, 3
    OUT 'GP/GV/TU id 0x'
    call out_hex
    cmp eax, 0x137
    jne .ce
    OUT ' (GP107: GTX 1050 / 1050 Ti)'
.ce:
    cmp eax, 0x136
    jne .ce2
    OUT ' (GP106)'
.ce2:
    cmp eax, 0x167
    jne .ce3
    OUT ' (TU117: GTX 1650)'
.ce3:
    call emits
    jmp .r
.off:
    OUT '             registers not readable now (powered down or not enabled)'
    call emit
.r:
    POPALL
    ret

; =============================================================================
;  Screen (GOP)
; =============================================================================
sec_gop:
    PUSHALL
    lea rsi, [s_t_gop]
    call title
    lea rcx, [guid_gop]
    xor edx, edx
    lea r8, [tmp_ptr]
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_PROT]
    call efi
    test rax, rax
    jnz .none
    mov rbx, [tmp_ptr]
    mov r12, [rbx + 24]         ; Mode
    mov rax, [r12 + 24]
    mov [gop_fb], rax
    OUT 'Frame buffer at '
    call out_x
    OUT ', '
    mov rax, [r12 + 32]
    call out_size
    OUT ', mode '
    mov eax, [r12 + 4]
    call out_dec
    OUT ' of '
    mov eax, [r12]
    call out_dec
    call emit
    xor r13d, r13d
.m:
    cmp r13d, [r12]
    jae .r
    cmp r13d, 64
    jae .r
    mov rcx, rbx                ; QueryMode
    mov edx, r13d
    lea r8, [tmp_n]
    lea r9, [tmp_ptr2]
    mov rax, [rbx]
    call efi
    test rax, rax
    jnz .mn
    mov rsi, [tmp_ptr2]
    OUT '  mode '
    mov eax, r13d
    call out_dec
    OUT ': '
    mov eax, [rsi + 4]
    call out_dec
    mov al, 'x'
    call out_c
    mov eax, [rsi + 8]
    call out_dec
    OUT ', format '
    mov eax, [rsi + 12]
    call out_dec
    OUT ', stride '
    mov eax, [rsi + 32]
    call out_dec
    call emit
    mov rcx, [tmp_ptr2]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi
.mn:
    inc r13d
    jmp .m
.none:
    OUT 'No graphics output protocol.'
    call emit
.r:
    POPALL
    ret

; =============================================================================
;  Disks: every block device, what it is, and how fast it reads
; =============================================================================
sec_disks:
    PUSHALL
    lea rsi, [s_t_disks]
    call title
    mov rcx, 1024 * 1024        ; read buffer
    call alloc_pages
    mov [rd_buf], rax
    mov ecx, 2
    lea rdx, [guid_blockio]
    xor r8d, r8d
    lea r9, [tmp_n]
    lea r10, [tmp_ptr]
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi
    test rax, rax
    jnz .r
    mov r12, [tmp_ptr]
    mov r13, [tmp_n]
    xor r14d, r14d
.h:
    cmp r14, r13
    jae .free
    mov rcx, [r12 + r14 * 8]
    lea rdx, [guid_blockio]
    lea r8, [tmp_ptr2]
    mov rax, [bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi
    test rax, rax
    jnz .next
    mov rbx, [tmp_ptr2]         ; Block I/O
    mov r15, [rbx + 8]          ; Media
    OUT '  '
    mov rcx, [r12 + r14 * 8]    ; what kind: from the device path
    call out_devpath
    mov ecx, 40
    call out_pad
    cmp byte [r15 + 5], 0
    je .nomedia
    mov rax, [r15 + 24]         ; size = (last block + 1) * block size
    inc rax
    mov ecx, [r15 + 12]
    imul rax, rcx
    call out_size
    OUT ', '
    mov eax, [r15 + 12]
    call out_dec
    OUT ' B blocks'
    cmp byte [r15 + 4], 0
    je .fixed
    OUT ', removable'
.fixed:
    cmp byte [r15 + 6], 0
    je .whole
    OUT ', partition'
    call emit
    jmp .next
.whole:
    cmp byte [r15 + 7], 0
    je .rw
    OUT ', read-only'
.rw:
    call disk_speed
    call emits
    jmp .next
.nomedia:
    OUT 'no media'
    call emit
.next:
    inc r14
    jmp .h
.free:
    mov rcx, r12
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi
.r:
    mov rax, [rd_buf]
    mov rcx, 1024 * 1024
    call free_pages
    POPALL
    ret

; RBX = Block I/O, R15 = its media: read 64 MB from the start, show MB/s
disk_speed:
    PUSHALL
    cmp qword [rd_buf], 0
    je .r
    mov ecx, [r15 + 12]
    test ecx, ecx
    jz .r
    cmp ecx, 4096
    ja .r
    mov rax, [r15 + 24]
    inc rax
    imul rax, rcx
    cmp rax, 128 * 1024 * 1024
    jb .r
    mov dword [rd_mb], 0
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    xor r13d, r13d              ; LBA
.l:
    mov rcx, rbx
    mov edx, [r15]              ; MediaId
    mov r8, r13
    mov r9d, 1024 * 1024
    mov r10, [rd_buf]
    mov rax, [rbx + 24]         ; ReadBlocks
    call efi
    test rax, rax
    jnz .fail
    mov eax, 1024 * 1024
    xor edx, edx
    div dword [r15 + 12]
    add r13, rax
    inc dword [rd_mb]
    cmp dword [rd_mb], 64
    jb .l
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12
    mov rcx, rax
    mov rax, 64 * 1024 * 1024
    call rate_mb                ; -> RAX MB/s
    OUT ', reads '
    call out_dec
    OUT ' MB/s'
    jmp .r
.fail:
    OUT ', read error'
.r:
    POPALL
    ret

; RAX = bytes moved, RCX = TSC ticks it took -> RAX = MB per second
rate_mb:
    push rdx
    push rcx
    test rcx, rcx
    jnz .ok
    inc rcx
.ok:
    mul qword [tsc_hz]          ; bytes * ticks/s / ticks
    div rcx
    xor edx, edx
    mov ecx, 1000000
    div rcx
    pop rcx
    pop rdx
    ret

; RCX = handle: its device path, briefly ("PciRoot/PCI(1D.0)/NVMe(1)")
out_devpath:
    PUSHALL
    lea rdx, [guid_devpath]
    lea r8, [tmp_ptr3]
    mov rax, [bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi
    test rax, rax
    jnz .none
    mov rsi, [tmp_ptr3]
    xor r12d, r12d
.n:
    inc r12d
    cmp r12d, 16
    ja .r
    movzx eax, byte [rsi]
    movzx ecx, byte [rsi + 1]
    movzx edx, word [rsi + 2]
    cmp eax, 0x7F
    je .r
    cmp edx, 4
    jb .r
    cmp r12d, 1
    je .first
    mov al, '/'
    call out_c
.first:
    movzx eax, byte [rsi]
    shl eax, 8
    or eax, ecx
    cmp eax, 0x0101
    je .pci
    cmp eax, 0x0201
    je .acpi
    cmp eax, 0x0305
    je .usb
    cmp eax, 0x0317
    je .nvme
    cmp eax, 0x0312
    je .sata
    cmp eax, 0x0301
    je .ata
    cmp eax, 0x030F
    je .usbc
    cmp eax, 0x0401
    je .hd
    cmp eax, 0x0402
    je .cd
    cmp eax, 0x0110
    je .ctrl
    cmp eax, 0x030B
    je .macn
    cmp eax, 0x030C
    je .ip4n
    cmp eax, 0x030D
    je .ip6n
    shr eax, 8
    mov ecx, 2
    call out_hex
    mov al, '.'
    call out_c
    movzx eax, byte [rsi + 1]
    call out_hex
    jmp .adv
.pci:
    OUT 'PCI('
    movzx eax, byte [rsi + 5]
    mov ecx, 2
    call out_hex
    mov al, '.'
    call out_c
    movzx eax, byte [rsi + 4]
    mov ecx, 1
    call out_hex
    mov al, ')'
    call out_c
    jmp .adv
.acpi:
    OUT 'PciRoot'
    jmp .adv
.usb:
    OUT 'USB('
    movzx eax, byte [rsi + 4]
    call out_dec
    mov al, ')'
    call out_c
    jmp .adv
.usbc:
    OUT 'USBClass'
    jmp .adv
.macn:
    OUT 'MAC'
    jmp .adv
.ip4n:
    OUT 'IPv4'
    jmp .adv
.ip6n:
    OUT 'IPv6'
    jmp .adv
.nvme:
    OUT 'NVMe('
    mov eax, [rsi + 4]
    call out_dec
    mov al, ')'
    call out_c
    jmp .adv
.sata:
    OUT 'SATA('
    movzx eax, word [rsi + 4]
    call out_dec
    mov al, ')'
    call out_c
    jmp .adv
.ata:
    OUT 'ATA'
    jmp .adv
.hd:
    OUT 'HD('
    mov eax, [rsi + 4]
    call out_dec
    mov al, ')'
    call out_c
    jmp .adv
.cd:
    OUT 'CD'
    jmp .adv
.ctrl:
    OUT 'Ctrl'
.adv:
    movzx eax, word [rsi + 2]
    add rsi, rax
    jmp .n
.none:
    OUT '(no device path)'
.r:
    POPALL
    ret

; =============================================================================
;  How much memory a program can really get
; =============================================================================
sec_alloc:
    PUSHALL
    lea rsi, [s_t_alloc]
    call title
    mov dword [chunk_n], 0
    mov qword [alloc_total], 0
    mov qword [alloc_1g], 0
    lea rbx, [chunk_sizes]
.size:
    mov rcx, [rbx]
    test rcx, rcx
    jz .done
.more:
    cmp dword [chunk_n], MAX_CHUNKS
    jae .done
    call alloc_pages
    test rax, rax
    jz .next
    mov edx, [chunk_n]
    shl edx, 4
    lea rsi, [chunks]
    mov [rsi + rdx], rax
    mov [rsi + rdx + 8], rcx
    inc dword [chunk_n]
    add [alloc_total], rcx
    mov rax, 1024 * 1024 * 1024
    cmp rcx, rax
    jne .more
    add [alloc_1g], rcx
    jmp .more
.next:
    add rbx, 8
    jmp .size
.done:
    OUT 'Allocatable now  '
    mov rax, [alloc_total]
    call out_size
    OUT ' in '
    mov eax, [chunk_n]
    call out_dec
    OUT ' pieces ('
    mov rax, [alloc_1g]
    shr rax, 30
    call out_dec
    OUT ' whole GB pieces)'
    call emits
    xor r12d, r12d              ; give it all back
.f:
    cmp r12d, [chunk_n]
    jae .r
    lea rsi, [chunks]
    mov edx, r12d
    shl edx, 4
    mov rax, [rsi + rdx]
    mov rcx, [rsi + rdx + 8]
    call free_pages
    inc r12d
    jmp .f
.r:
    POPALL
    ret

; =============================================================================
;  Speed tests. Kernels: RSI = buffer, RCX = bytes (multiple of 1 KB),
;  RDX = passes. They keep XMM6-15 (they also run on the firmware's
;  processors, called as C functions).
; =============================================================================
%macro SAVE_XMM 0
    sub rsp, 160
    movdqu [rsp], xmm6
    movdqu [rsp + 16], xmm7
    movdqu [rsp + 32], xmm8
    movdqu [rsp + 48], xmm9
    movdqu [rsp + 64], xmm10
    movdqu [rsp + 80], xmm11
    movdqu [rsp + 96], xmm12
    movdqu [rsp + 112], xmm13
    movdqu [rsp + 128], xmm14
    movdqu [rsp + 144], xmm15
%endmacro
%macro REST_XMM 0
    movdqu xmm6, [rsp]
    movdqu xmm7, [rsp + 16]
    movdqu xmm8, [rsp + 32]
    movdqu xmm9, [rsp + 48]
    movdqu xmm10, [rsp + 64]
    movdqu xmm11, [rsp + 80]
    movdqu xmm12, [rsp + 96]
    movdqu xmm13, [rsp + 112]
    movdqu xmm14, [rsp + 128]
    movdqu xmm15, [rsp + 144]
    add rsp, 160
%endmacro

k_read_sse:
    push rsi
    push rcx
    push r8
.p:
    mov r8, rsi
    push rcx
.l:
    movdqa xmm0, [r8]
    movdqa xmm1, [r8 + 16]
    movdqa xmm2, [r8 + 32]
    movdqa xmm3, [r8 + 48]
    movdqa xmm0, [r8 + 64]
    movdqa xmm1, [r8 + 80]
    movdqa xmm2, [r8 + 96]
    movdqa xmm3, [r8 + 112]
    add r8, 128
    sub rcx, 128
    jnz .l
    pop rcx
    dec rdx
    jnz .p
    pop r8
    pop rcx
    pop rsi
    ret

k_read_avx:
    push rsi
    push rcx
    push r8
.p:
    mov r8, rsi
    push rcx
.l:
    vmovdqa ymm0, [r8]
    vmovdqa ymm1, [r8 + 32]
    vmovdqa ymm2, [r8 + 64]
    vmovdqa ymm3, [r8 + 96]
    vmovdqa ymm0, [r8 + 128]
    vmovdqa ymm1, [r8 + 160]
    vmovdqa ymm2, [r8 + 192]
    vmovdqa ymm3, [r8 + 224]
    add r8, 256
    sub rcx, 256
    jnz .l
    pop rcx
    dec rdx
    jnz .p
    vzeroupper
    pop r8
    pop rcx
    pop rsi
    ret

k_write_avx:
    push rsi
    push rcx
    push r8
    vpxor ymm0, ymm0, ymm0
.p:
    mov r8, rsi
    push rcx
.l:
    vmovdqa [r8], ymm0
    vmovdqa [r8 + 32], ymm0
    vmovdqa [r8 + 64], ymm0
    vmovdqa [r8 + 96], ymm0
    add r8, 128
    sub rcx, 128
    jnz .l
    pop rcx
    dec rdx
    jnz .p
    vzeroupper
    pop r8
    pop rcx
    pop rsi
    ret

k_write_sse:
    push rsi
    push rcx
    push r8
    pxor xmm0, xmm0
.p:
    mov r8, rsi
    push rcx
.l:
    movdqa [r8], xmm0
    movdqa [r8 + 16], xmm0
    movdqa [r8 + 32], xmm0
    movdqa [r8 + 48], xmm0
    add r8, 64
    sub rcx, 64
    jnz .l
    pop rcx
    dec rdx
    jnz .p
    pop r8
    pop rcx
    pop rsi
    ret

; RDX = iterations: 10 independent FMA chains, 8 floats each
; (160 floating point operations per iteration)
k_fma:
    SAVE_XMM
    vxorps ymm0, ymm0, ymm0
    vxorps ymm1, ymm1, ymm1
    vxorps ymm2, ymm2, ymm2
    vxorps ymm3, ymm3, ymm3
    vxorps ymm4, ymm4, ymm4
    vxorps ymm5, ymm5, ymm5
    vxorps ymm6, ymm6, ymm6
    vxorps ymm7, ymm7, ymm7
    vxorps ymm8, ymm8, ymm8
    vxorps ymm9, ymm9, ymm9
    vxorps ymm10, ymm10, ymm10
    vxorps ymm11, ymm11, ymm11
.l:
    vfmadd231ps ymm0, ymm10, ymm11
    vfmadd231ps ymm1, ymm10, ymm11
    vfmadd231ps ymm2, ymm10, ymm11
    vfmadd231ps ymm3, ymm10, ymm11
    vfmadd231ps ymm4, ymm10, ymm11
    vfmadd231ps ymm5, ymm10, ymm11
    vfmadd231ps ymm6, ymm10, ymm11
    vfmadd231ps ymm7, ymm10, ymm11
    vfmadd231ps ymm8, ymm10, ymm11
    vfmadd231ps ymm9, ymm10, ymm11
    dec rdx
    jnz .l
    vzeroupper
    REST_XMM
    ret

; RDX = iterations: 10 chains of VPMADDUBSW (int8 x int8 -> int16 pairs,
; the core of quantised dot products): 640 operations per iteration
k_int8:
    SAVE_XMM
    vpxor ymm10, ymm10, ymm10
    vpxor ymm11, ymm11, ymm11
.l:
    vpmaddubsw ymm0, ymm10, ymm11
    vpmaddubsw ymm1, ymm10, ymm11
    vpmaddubsw ymm2, ymm10, ymm11
    vpmaddubsw ymm3, ymm10, ymm11
    vpmaddubsw ymm4, ymm10, ymm11
    vpmaddubsw ymm5, ymm10, ymm11
    vpmaddubsw ymm6, ymm10, ymm11
    vpmaddubsw ymm7, ymm10, ymm11
    vpmaddubsw ymm8, ymm10, ymm11
    vpmaddubsw ymm9, ymm10, ymm11
    dec rdx
    jnz .l
    vzeroupper
    REST_XMM
    ret

; RAX = kernel -> RAX = TSC ticks for it (RSI, RCX, RDX as the kernel wants)
time_kernel:
    push rbx
    push r12
    push rdx
    mov rbx, rax
    push rdx
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    pop rdx
    call rbx
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12
    pop rdx
    pop r12
    pop rbx
    ret

; get the big test buffer (bench_buf, bench_size), touched once
bench_mem:
    cmp qword [bench_buf], 0
    jne .ok
    mov rcx, BENCH_SIZE
    call alloc_pages
    test rax, rax
    jnz .got
    mov rcx, BENCH_SMALL
    call alloc_pages
    test rax, rax
    jz .ok
.got:
    mov [bench_buf], rax
    mov [bench_size], rcx
    push rsi
    push rdx
    mov rsi, rax
    mov edx, 1
    call k_write_sse
    pop rdx
    pop rsi
.ok:
    ret

sec_bench1:
    PUSHALL
    lea rsi, [s_t_bench1]
    call title
    call bench_mem
    cmp qword [bench_buf], 0
    jne .go
    OUT 'Not enough memory for the tests.'
    call emits
    jmp .r
.go:
    OUT 'Test buffer '
    mov rax, [bench_size]
    call out_size
    call emit
    ; read, SSE2 (best of 3)
    lea rbx, [k_read_sse]
    call best3
    mov [bw_read_sse], rax
    OUT 'Memory read, 1 core, SSE2     '
    call out_mbs
    call emits
    lea rbx, [k_write_sse]
    call best3
    OUT 'Memory write, 1 core, SSE2    '
    call out_mbs
    call emit
    cmp byte [avx_on], 0
    je .noavx
    cmp byte [has_avx2], 0
    je .noavx
    lea rbx, [k_read_avx]
    call best3
    mov [bw_read_avx], rax
    OUT 'Memory read, 1 core, AVX2     '
    call out_mbs
    call emits
    lea rbx, [k_write_avx]
    call best3
    OUT 'Memory write, 1 core, AVX2    '
    call out_mbs
    call emit
    cmp byte [has_fma], 0
    je .noavx
    mov rdx, 20000000           ; FMA: 20 M iterations
    lea rax, [k_fma]
    call time_kernel
    mov rcx, rax
    mov rax, 160 * 20000000
    call rate_g10
    mov [gflops1], rax
    OUT 'FP32 FMA, 1 core              '
    call out_dec1
    OUT ' GFLOPS'
    call emits
    mov rdx, 20000000
    lea rax, [k_int8]
    call time_kernel
    mov rcx, rax
    mov rax, 640 * 20000000
    call rate_g10
    OUT 'int8 multiply-add, 1 core     '
    call out_dec1
    OUT ' GOPS'
    call emits
    jmp .r
.noavx:
    OUT 'AVX2/FMA tests skipped (not available).'
    call emits
.r:
    POPALL
    ret

; RBX = kernel: run it over the buffer 3 times -> RAX = best MB/s
best3:
    push rcx
    push rdx
    push rsi
    push r12
    push r13
    xor r12d, r12d
    mov r13d, 3
.l:
    mov rsi, [bench_buf]
    mov rcx, [bench_size]
    mov edx, 1
    mov rax, rbx
    call time_kernel
    mov rcx, rax
    mov rax, [bench_size]
    call rate_mb
    cmp rax, r12
    jbe .n
    mov r12, rax
.n:
    dec r13d
    jnz .l
    mov rax, r12
    pop r13
    pop r12
    pop rsi
    pop rdx
    pop rcx
    ret

out_mbs:                        ; RAX = MB/s -> "21.3 GB/s"
    push rax
    push rdx
    push rcx
    xor edx, edx
    mov ecx, 100
    div rcx
    call out_dec1
    OUT ' GB/s'
    pop rcx
    pop rdx
    pop rax
    ret

; RAX = operations, RCX = ticks -> RAX = tenths of G-operations per second
rate_g10:
    push rdx
    push rcx
    test rcx, rcx
    jnz .ok
    inc rcx
.ok:
    mul qword [tsc_hz]
    div rcx
    xor edx, edx
    mov ecx, 100000000
    div rcx
    pop rcx
    pop rdx
    ret

; =============================================================================
;  All cores at once, through the firmware's MP Services
; =============================================================================
sec_benchn:
    PUSHALL
    lea rsi, [s_t_benchn]
    call title
    lea rcx, [guid_mp]
    xor edx, edx
    lea r8, [mp]
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_PROT]
    call efi
    test rax, rax
    jz .have
    OUT 'The firmware offers no MP Services: only one core can be used this way.'
    call emits
    jmp .r
.have:
    mov rcx, [mp]               ; GetNumberOfProcessors
    lea rdx, [n_cpus]
    lea r8, [n_enabled]
    mov rax, [rcx]
    call efi
    test rax, rax
    jnz .r
    OUT 'Processors (firmware)  '
    mov rax, [n_cpus]
    call out_dec
    OUT ' logical, '
    mov rax, [n_enabled]
    call out_dec
    OUT ' enabled'
    call emits
    xor r12d, r12d
.info:
    cmp r12, [n_cpus]
    jae .infod
    cmp r12d, MAX_CPUS
    jae .infod
    mov rcx, [mp]               ; GetProcessorInfo
    mov rdx, r12
    lea r8, [pinfo]
    mov rax, [rcx + 8]
    call efi
    test rax, rax
    jnz .in
    OUT '  CPU '
    mov rax, r12
    call out_dec
    OUT ': APIC '
    mov rax, [pinfo]
    call out_dec
    OUT ', package '
    mov eax, [pinfo + 12]
    call out_dec
    OUT ' core '
    mov eax, [pinfo + 16]
    call out_dec
    OUT ' thread '
    mov eax, [pinfo + 20]
    call out_dec
    test dword [pinfo + 8], 1
    jz .nbsp
    OUT ' (boot processor)'
.nbsp:
    call emit
.in:
    inc r12
    jmp .info
.infod:
    mov rax, [n_enabled]
    dec rax                     ; the processors other than this one
    mov [n_aps], rax
    jz .r
    call bench_mem
    cmp qword [bench_buf], 0
    je .r
    ; memory read on every other processor at once
    mov qword [ap_kernel], 0    ; 0 = read
    call run_aps
    jc .apfail
    mov rax, [ap_bytes]
    mov rcx, [ap_ticks]
    call rate_mb
    mov [bw_all], rax
    OUT 'Memory read, '
    mov rax, [n_aps]
    call out_dec
    OUT ' cores together        '
    mov rax, [bw_all]
    call out_mbs
    call emits
    cmp byte [has_fma], 0
    je .r
    cmp byte [avx_on], 0
    je .r
    mov qword [ap_kernel], 1    ; 1 = FMA
    call run_aps
    jc .apfail
    mov rax, [ap_bytes]         ; (operations, for this kernel)
    mov rcx, [ap_ticks]
    call rate_g10
    mov [gflops_all], rax
    OUT 'FP32 FMA, '
    mov rax, [n_aps]
    call out_dec
    OUT ' cores together           '
    mov rax, [gflops_all]
    call out_dec1
    OUT ' GFLOPS'
    call emits
    jmp .r
.apfail:
    OUT 'Running code on the other processors failed (status '
    mov rax, [ap_status]
    call out_x
    OUT ').'
    call emits
.r:
    POPALL
    ret

; Run ap_kernel on all other processors at the same time.
; -> ap_bytes (bytes or operations, all together), ap_ticks (first start to
; last finish), CF=1 if the firmware refused
run_aps:
    PUSHALL
    mov dword [ap_arrived], 0
    mov dword [ap_index], 0
    mov dword [ap_done], 0
    mov rax, [bench_size]       ; a slice of the buffer each, 4 KB aligned
    xor edx, edx
    div qword [n_aps]
    and rax, ~4095
    mov [ap_slice], rax
    mov rax, -1
    mov [ap_first], rax
    mov qword [ap_last], 0
    mov rax, [tsc_hz]           ; give up waiting for stragglers after 2 s
    shl rax, 1
    mov [ap_wait], rax
    mov rcx, [mp]
    lea rdx, [ap_proc]
    xor r8d, r8d                ; all at once
    xor r9d, r9d                ; no event: wait here
    mov r10, 30000000           ; 30 s timeout
    xor r11d, r11d
    mov qword [efi_a7], 0
    mov rax, [rcx + 16]         ; StartupAllAPs
    call efi
    mov [ap_status], rax
    test rax, rax
    jnz .fail
    mov eax, [ap_done]
    test eax, eax
    jz .fail
    cmp qword [ap_kernel], 0
    jne .ops
    imul rax, [ap_slice]
    imul rax, rax, 4            ; 4 passes each
    jmp .set
.ops:
    mov rcx, 160 * 20000000
    imul rax, rcx
.set:
    mov [ap_bytes], rax
    mov rax, [ap_last]
    sub rax, [ap_first]
    mov [ap_ticks], rax
    POPALL
    clc
    ret
.fail:
    POPALL
    stc
    ret

; Runs on each other processor (a C function: RCX = argument)
ap_proc:
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    sub rsp, 8
    cmp byte [avx_on], 0        ; AVX on this processor too
    je .noavx
    mov rax, cr4
    or eax, 1 << 18
    mov cr4, rax
    xor ecx, ecx
    xgetbv
    or eax, 7
    xor ecx, ecx
    xsetbv
.noavx:
    mov eax, 1                  ; which slice
    lock xadd [ap_index], eax
    mov r12d, eax
    lock inc dword [ap_arrived] ; start together
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r13, rax
.wait:
    mov eax, [ap_arrived]
    cmp rax, [n_aps]
    jae .go
    pause
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r13
    cmp rax, [ap_wait]
    jb .wait
.go:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r13, rax                ; my start
    cmp qword [ap_kernel], 0
    jne .fma
    mov rax, [ap_slice]
    imul rax, r12
    mov rsi, [bench_buf]
    add rsi, rax
    mov rcx, [ap_slice]
    mov edx, 4
    cmp byte [avx_on], 0
    je .sse
    cmp byte [has_avx2], 0
    je .sse
    call k_read_avx
    jmp .done
.sse:
    call k_read_sse
    jmp .done
.fma:
    mov edx, 20000000
    call k_fma
.done:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rbx, rax
.first:                         ; ap_first = min(start), ap_last = max(end)
    mov rax, [ap_first]
    cmp r13, rax
    jae .last
    lock cmpxchg [ap_first], r13
    jnz .first
.last:
    mov rax, [ap_last]
    cmp rbx, rax
    jbe .count
    lock cmpxchg [ap_last], rbx
    jnz .last
.count:
    lock inc dword [ap_done]
    add rsp, 8
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    ret

; =============================================================================
;  The target model: Qwen3-Coder-30B-A3B-Instruct
; =============================================================================
sec_model:
    PUSHALL
    lea rsi, [s_t_model]
    call title
    lea rsi, [s_model_notes]
    call out_lines
    ; memory a program can have, in MB
    mov rax, [alloc_total]
    test rax, rax
    jnz .a
    mov rax, [ram_free]
.a:
    shr rax, 20
    mov [avail_mb], rax
    ; bandwidth to use: all cores if measured, else one core
    mov rax, [bw_all]
    test rax, rax
    jnz .b
    mov rax, [bw_read_avx]
    test rax, rax
    jnz .b
    mov rax, [bw_read_sse]
.b:
    mov [bw_use], rax
    call emit
    OUT 'Memory a program can use: '
    mov rax, [avail_mb]
    shl rax, 20
    call out_size
    cmp qword [bw_use], 0
    je .nb
    OUT ', memory read speed used for estimates: '
    mov rax, [bw_use]
    call out_mbs
.nb:
    call emit
    call emit
    OUT 'Quant     File     + KV 8K   + KV 32K   Fits (8K / 32K)   Est. tokens/s'
    call emit
    lea rbx, [quants]
    mov qword [best_name], 0
.q:
    mov eax, [rbx]              ; file size in MB, 0 = end
    test eax, eax
    jz .qd
    mov r12d, eax
    lea rsi, [rbx + 4]
    call out_s
    mov ecx, 10
    call out_pad
    mov eax, r12d
    shl rax, 20
    call out_size
    mov ecx, 19
    call out_pad
    lea rax, [r12 + KV8K_MB + OVERHEAD_MB]
    shl rax, 20
    call out_size
    mov ecx, 29
    call out_pad
    lea rax, [r12 + KV32K_MB + OVERHEAD_MB]
    shl rax, 20
    call out_size
    mov ecx, 40
    call out_pad
    lea rax, [r12 + KV8K_MB + OVERHEAD_MB]
    cmp rax, [avail_mb]
    ja .no8
    OUT 'yes'
    lea rsi, [rbx + 4]          ; the biggest quant that fits with 8K
    mov [best_name], rsi
    mov [best_mb], r12
    jmp .k32
.no8:
    OUT 'no '
.k32:
    OUT ' / '
    lea rax, [r12 + KV32K_MB + OVERHEAD_MB]
    cmp rax, [avail_mb]
    ja .no32
    OUT 'yes'
    jmp .tok
.no32:
    OUT 'no '
.tok:
    mov ecx, 58
    call out_pad
    cmp qword [bw_use], 0
    je .nobw
    mov eax, r12d
    call tok_estimate
    call out_dec1
    jmp .tokd
.nobw:
    OUT '- (not measured)'
.tokd:
    call emit
    ; the next entry
    lea rsi, [rbx + 4]
.qz:
    lodsb
    test al, al
    jnz .qz
    mov rbx, rsi
    jmp .q
.qd:
    call emit
    mov dword [line_color], 0x9CF08A
    cmp qword [best_name], 0
    je .none
    OUT 'Qwen3-Coder-30B-A3B: largest that fits with an 8K context is '
    mov rsi, [best_name]
    call out_s
    OUT ' ('
    mov rax, [best_mb]
    shl rax, 20
    call out_size
    OUT ')'
    cmp qword [bw_use], 0
    je .bd
    OUT ', about '
    mov rax, [best_mb]
    call tok_estimate
    call out_dec1
    OUT ' tokens/s at best'
.bd:
    call emits
    jmp .r
.none:
    mov dword [line_color], 0xFF7070
    OUT 'Qwen3-Coder-30B-A3B does not fit in the memory available here.'
    call emits
.r:
    POPALL
    ret

; EAX = model file MB -> RAX = tenths of tokens per second, if every token
; reads the active weights (about 3.3 of 30.5 billion parameters) once
tok_estimate:
    push rcx
    push rdx
    mov ecx, eax
    imul rcx, rcx, ACTIVE_PERMILLE
    xor edx, edx
    mov rax, rcx
    mov ecx, 1000
    div rcx                     ; MB read per token
    lea rcx, [rax + 1]
    mov rax, [bw_use]
    imul rax, rax, 10
    xor edx, edx
    div rcx
    pop rdx
    pop rcx
    ret

out_lines:                      ; RSI = lines separated by 10, ending in 0
    push rax
.l:
    lodsb
    test al, al
    jz .d
    cmp al, 10
    je .nl
    call out_c
    jmp .l
.nl:
    call emit
    jmp .l
.d:
    call emit
    pop rax
    ret

; =============================================================================
;  Data
; =============================================================================
ACTIVE_PERMILLE equ 108         ; 3.3 B active / 30.5 B parameters
KV8K_MB         equ 768         ; 48 layers x 4 KV heads x 128 x 2 (K, V) x fp16
KV32K_MB        equ 3072        ;   = 96 KB per token
OVERHEAD_MB     equ 1024        ; activations, scratch, the program

quants:                         ; GGUF file size in MB (approximate), name
    dd 12800
    db 'Q3_K_S', 0
    dd 14700
    db 'Q3_K_M', 0
    dd 17500
    db 'Q4_K_S', 0
    dd 18600
    db 'Q4_K_M', 0
    dd 21100
    db 'Q5_K_S', 0
    dd 21700
    db 'Q5_K_M', 0
    dd 25100
    db 'Q6_K', 0
    dd 32500
    db 'Q8_0', 0
    dd 0

s_model_notes:
    db 'Qwen3-Coder-30B-A3B-Instruct: mixture of experts, 30.5 B parameters, 3.3 B active per token', 10
    db '(128 experts, 8 used), 48 layers, 32 query / 4 key-value heads of 128, native context 256K.', 10
    db 'Sizes are those of the usual GGUF files and only approximate. Every generated token reads', 10
    db 'the active weights once, so tokens/s is at best (memory read speed) / (active weights); real', 10
    db 'code reaches maybe 50-70 % of it. Prompt processing is limited by FMA speed instead.', 10
    db 'The GPU (3 GB) is not counted: AsmOS has no NVIDIA driver, see the GPU lines above.', 0

chunk_sizes:
    dq 1024 * 1024 * 1024, 256 * 1024 * 1024, 64 * 1024 * 1024, 16 * 1024 * 1024, 0

msr_list:
    dd 0xCE
    db 'PLATFORM_INFO', 0
    dd 0x1A0
    db 'IA32_MISC_ENABLE', 0
    dd 0x198
    db 'IA32_PERF_STATUS', 0
    dd 0x199
    db 'IA32_PERF_CTL', 0
    dd 0x1AD
    db 'TURBO_RATIO_LIMIT', 0
    dd 0x606
    db 'RAPL_POWER_UNIT', 0
    dd 0x610
    db 'PKG_POWER_LIMIT', 0
    dd 0x1A2
    db 'TEMPERATURE_TARGET', 0
    dd 0x19C
    db 'IA32_THERM_STATUS', 0
    dd 0

; feature table: register (index into feat_regs), bit, name
feat_regs:
    dd f1_edx - start + 8, f1_ecx - start + 8, f7_ebx - start + 8
    dd f7_ecx - start + 8, f7_edx - start + 8, x1_ecx - start + 8
    dd x1_edx - start + 8, f71_eax - start + 8
features:
    db 0, 0, 'fpu', 0
    db 0, 4, 'tsc', 0
    db 0, 5, 'msr', 0
    db 0, 9, 'apic', 0
    db 0, 15, 'cmov', 0
    db 0, 19, 'clflush', 0
    db 0, 23, 'mmx', 0
    db 0, 25, 'sse', 0
    db 0, 26, 'sse2', 0
    db 0, 28, 'htt', 0
    db 1, 0, 'sse3', 0
    db 1, 1, 'pclmulqdq', 0
    db 1, 9, 'ssse3', 0
    db 1, 12, 'fma', 0
    db 1, 13, 'cx16', 0
    db 1, 19, 'sse4.1', 0
    db 1, 20, 'sse4.2', 0
    db 1, 21, 'x2apic', 0
    db 1, 22, 'movbe', 0
    db 1, 23, 'popcnt', 0
    db 1, 25, 'aes', 0
    db 1, 26, 'xsave', 0
    db 1, 27, 'osxsave', 0
    db 1, 28, 'avx', 0
    db 1, 29, 'f16c', 0
    db 1, 30, 'rdrand', 0
    db 1, 31, 'hypervisor', 0
    db 2, 3, 'bmi1', 0
    db 2, 5, 'avx2', 0
    db 2, 8, 'bmi2', 0
    db 2, 9, 'erms', 0
    db 2, 16, 'avx512f', 0
    db 2, 17, 'avx512dq', 0
    db 2, 18, 'rdseed', 0
    db 2, 19, 'adx', 0
    db 2, 21, 'avx512ifma', 0
    db 2, 23, 'clflushopt', 0
    db 2, 28, 'avx512cd', 0
    db 2, 29, 'sha', 0
    db 2, 30, 'avx512bw', 0
    db 2, 31, 'avx512vl', 0
    db 3, 1, 'avx512vbmi', 0
    db 3, 11, 'avx512vnni', 0
    db 3, 12, 'avx512bitalg', 0
    db 3, 14, 'avx512vpopcntdq', 0
    db 4, 22, 'amx-bf16', 0
    db 4, 23, 'avx512fp16', 0
    db 4, 24, 'amx-tile', 0
    db 4, 25, 'amx-int8', 0
    db 5, 0, 'lahf_lm', 0
    db 5, 5, 'lzcnt', 0
    db 5, 8, 'prefetchw', 0
    db 6, 11, 'syscall', 0
    db 6, 20, 'nx', 0
    db 6, 26, 'pdpe1gb', 0
    db 6, 27, 'rdtscp', 0
    db 6, 29, 'lm', 0
    db 7, 4, 'avx-vnni', 0
    db 7, 5, 'avx512bf16', 0
    db 0xFF

cachetypes   db '-', 0, 'data', 0, 'instruction', 0, 'unified', 0, 0
memtypes:
    db '?', 0, 'other', 0, 'unknown', 0, 'DRAM', 0, 'EDRAM', 0, 'VRAM', 0, 'SRAM', 0
    db 'RAM', 0, 'ROM', 0, 'FLASH', 0, 'EEPROM', 0, 'FEPROM', 0, 'EPROM', 0, 'CDRAM', 0
    db '3DRAM', 0, 'SDRAM', 0, 'SGRAM', 0, 'RDRAM', 0, 'DDR', 0, 'DDR2', 0, 'DDR2 FB', 0
    db '?', 0, '?', 0, '?', 0, 'DDR3', 0, 'FBD2', 0, 'DDR4', 0, 'LPDDR', 0, 'LPDDR2', 0
    db 'LPDDR3', 0, 'LPDDR4', 0, 'logical', 0, 'HBM', 0, 'HBM2', 0, 'DDR5', 0, 'LPDDR5', 0, 0
mmtypes:
    db 'reserved', 0, 'loader code', 0, 'loader data', 0, 'boot services code', 0
    db 'boot services data', 0, 'runtime code', 0, 'runtime data', 0, 'free', 0
    db 'unusable', 0, 'ACPI reclaimable', 0, 'ACPI NVS', 0, 'MMIO', 0, 'MMIO ports', 0
    db 'PAL code', 0, 'persistent', 0, 'other', 0, 0
pmprofiles:
    db 'unspecified', 0, 'desktop', 0, 'mobile (laptop)', 0, 'workstation', 0
    db 'enterprise server', 0, 'SOHO server', 0, 'appliance', 0, 'performance server', 0
    db 'tablet', 0, 0
pcie_types:
    db 'endpoint', 0, 'legacy endpoint', 0, '?', 0, '?', 0, 'root port', 0
    db 'upstream switch port', 0, 'downstream switch port', 0, 'PCIe-to-PCI bridge', 0
    db 'PCI-to-PCIe bridge', 0, 'integrated endpoint', 0, 'event collector', 0, 0
pcie_speeds:
    db '?', 0, '2.5 GT/s', 0, '5 GT/s', 0, '8 GT/s', 0, '16 GT/s', 0, '32 GT/s', 0
    db '64 GT/s', 0, 0
pci_classes:                    ; class:subclass, name
    dw 0x0106
    db 'SATA', 0
    dw 0x0108
    db 'NVMe', 0
    dw 0x0104
    db 'RAID', 0
    dw 0x0200
    db 'Ethernet', 0
    dw 0x0280
    db 'network (Wi-Fi)', 0
    dw 0x0300
    db 'VGA display', 0
    dw 0x0302
    db '3D display', 0
    dw 0x0380
    db 'display', 0
    dw 0x0403
    db 'audio', 0
    dw 0x0600
    db 'host bridge', 0
    dw 0x0601
    db 'ISA bridge', 0
    dw 0x0604
    db 'PCI bridge', 0
    dw 0x0C03
    db 'USB', 0
    dw 0x0C05
    db 'SMBus', 0
    dw 0x0C80
    db 'serial bus', 0
    dw 0x1180
    db 'signal processing (thermal)', 0
    dw 0x0780
    db 'communication (ME)', 0
    dw 0x0805
    db 'SD host', 0
    dw 0x0880
    db 'system peripheral', 0
    dw 0x0D11
    db 'Bluetooth', 0
    dw 0xFFFF

guid_sfs:     GUID 0x964e5b22, 0x6459, 0x11d2, 0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b
guid_blockio: GUID 0x964e5b21, 0x6459, 0x11d2, 0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b
guid_devpath: GUID 0x09576e91, 0x6d3f, 0x11d2, 0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b
guid_gop:     GUID 0x9042a9de, 0x23dc, 0x4a38, 0x96, 0xfb, 0x7a, 0xde, 0xd0, 0x80, 0x51, 0x6a
guid_mp:      GUID 0x3fdda605, 0xa76e, 0x4f46, 0xad, 0x29, 0x12, 0xf4, 0x53, 0x1b, 0x3d, 0x08
guid_smbios3: GUID 0xf2fd1544, 0x9794, 0x4a2c, 0x99, 0x2e, 0xe5, 0xbb, 0xcf, 0x20, 0xe3, 0x94
guid_smbios:  GUID 0xeb9d2d31, 0x2d88, 0x11d3, 0x9a, 0x16, 0x00, 0x90, 0x27, 0x3f, 0xc1, 0x4d
guid_acpi20:  GUID 0x8868e871, 0xe4f1, 0x11d3, 0xbc, 0x22, 0x00, 0x80, 0xc7, 0x3c, 0x88, 0x81
guid_acpi10:  GUID 0xeb9d2d30, 0x2d88, 0x11d3, 0x9a, 0x16, 0x00, 0x90, 0x27, 0x3f, 0xc1, 0x4d

w_bootfile   dw __utf16__('\EFI\BOOT\BOOTX64.EFI'), 0
w_report     dw __utf16__('\HWPOLL.TXT'), 0
w_nobench    db 'nobench', 0
net_only     db 0
hexd         db '0123456789ABCDEF'

s_banner     db 'hwpoll: surveying this PC (the report goes to \HWPOLL.TXT)...', 10, 0
s_nomem      db 'hwpoll: not enough memory.', 10, 0
s_more       db '-- more (any key) --', 0
s_p_firmware db '  firmware', 10, 0
s_p_smbios   db '  system tables (SMBIOS)', 10, 0
s_p_cpu      db '  processor', 10, 0
s_p_mem      db '  memory map', 10, 0
s_p_acpi     db '  ACPI', 10, 0
s_p_pci      db '  PCI devices', 10, 0
s_p_gop      db '  screen modes', 10, 0
s_p_disks    db '  disks (reading 64 MB from each, a few seconds)', 10, 0
s_p_alloc    db '  how much memory can be allocated', 10, 0
s_p_bench1   db '  speed tests on one core (about 20 s)', 10, 0
s_p_benchn   db '  speed tests on all cores', 10, 0
s_t_firmware db 'Firmware', 0
s_t_smbios   db 'System (SMBIOS)', 0
s_t_cpu      db 'Processor', 0
s_t_cregs    db 'Control and model-specific registers', 0
s_t_memmap   db 'UEFI memory map', 0
s_t_acpi     db 'ACPI tables', 0
s_t_pci      db 'PCI devices', 0
s_t_gop      db 'Screen (GOP)', 0
s_t_disks    db 'Disks', 0
s_t_alloc    db 'Memory allocation test', 0
s_t_bench1   db 'Speed: one core', 0
s_t_benchn   db 'Speed: all cores', 0
s_t_model    db 'Target model: Qwen3-Coder-30B-A3B-Instruct', 0
s_bios_vendor db 'BIOS vendor      ', 0
s_bios_ver   db 'BIOS version     ', 0
s_bios_date  db 'BIOS date        ', 0
s_sys_maker  db 'Manufacturer     ', 0
s_sys_product db 'Model            ', 0
s_sys_version db 'Version          ', 0
s_sys_sku    db 'SKU              ', 0
s_sys_family db 'Family           ', 0
s_board      db 'Board            ', 0
s_cpu_socket db 'CPU socket       ', 0
s_cpu_ver    db 'CPU (SMBIOS)     ', 0
s_battery    db 'Battery          ', 0
s_by         db ', ', 0

; ---- variables -----------------------------------------------------------------
align 8
api_tab      dq 0
args         dq 0
entry_rsp    dq 0
st           dq 0
bs           dq 0
rep_buf      dq 0
rep_len      dq 0
vol_root     dq 0
tmp_ptr      dq 0
tmp_ptr2     dq 0
tmp_ptr3     dq 0
tmp_root     dq 0
tmp_file     dq 0
tmp_n        dq 0
efi_a7       dq 0
smb_base     dq 0
smb_end      dq 0
mem_smbios   dq 0
tsc_hz       dq 1
cr4_before   dq 0
msr_platform dq 0
msr_perfstat dq 0
msr_turbo    dq 0
msr_misc     dq 0
mm_size      dq 0
mm_alloc     dq 0
mm_buf       dq 0
mm_key       dq 0
mm_dsize     dq 48
mm_dver      dq 0
mm_types     times 16 dq 0
mm_biggest   dq 0
mm_biggest_at dq 0
ram_total    dq 0
ram_free     dq 0
gop_fb       dq 0
rd_buf       dq 0
alloc_total  dq 0
alloc_1g     dq 0
bench_buf    dq 0
bench_size   dq 0
bw_read_sse  dq 0
bw_read_avx  dq 0
bw_all       dq 0
bw_use       dq 0
gflops1      dq 0
gflops_all   dq 0
avail_mb     dq 0
best_name    dq 0
best_mb      dq 0
mp           dq 0
n_cpus       dq 0
n_enabled    dq 0
n_aps        dq 1
ap_kernel    dq 0
ap_slice     dq 0
ap_first     dq 0
ap_last      dq 0
ap_wait      dq 0
ap_bytes     dq 0
ap_ticks     dq 0
ap_status    dq 0
pinfo        times 8 dq 0
ap_index     dd 0
ap_arrived   dd 0
ap_done      dd 0
chunk_n      dd 0
rd_mb        dd 0
cols         dd 80
page_rows    dd 24
lines        dd 0
lpos         dd 0
line_color   dd 0xD8DEE9
xcr0_before  dd 0
cpu_max      dd 0
cpu_xmax     dd 0
f1_eax       dd 0
f1_ebx       dd 0
f1_ecx       dd 0
f1_edx       dd 0
f7_ebx       dd 0
f7_ecx       dd 0
f7_edx       dd 0
f71_eax      dd 0
x1_ecx       dd 0
x1_edx       dd 0
x7_edx       dd 0
threads_core dd 1
threads_pkg  dd 1
mhz_base     dd 0
mhz_max      dd 0
madt_cpus    dd 0
pci_count    dd 0
pd_id        dd 0
pd_class     dd 0
pd_hdr       dd 0
pd_subsys    dd 0
pd_cmd       dd 0
brand_p      dq 0
do_bench     db 1
saved_ok     db 0
hypervisor   db 0
has_avx      db 0
has_avx2     db 0
has_fma      db 0
avx_on       db 0
gpu_found    db 0
pd_dstate    db 0
pd_lw        db 0
vendor       times 16 db 0
brand        times 52 db 0
line         times LINE_MAX + 4 db 0
align 16
chunks       times MAX_CHUNKS * 2 dq 0

%include "hwpoll_net.inc"
