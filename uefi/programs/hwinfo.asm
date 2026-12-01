; =============================================================================
;  hwinfo.asm - show the computer's hardware: CPU, system details (SMBIOS),
;  PCI devices and ACPI tables
;
;      run hwinfo.bin            everything
;      run hwinfo.bin pci        only one section (cpu, smbios, pci or acpi)
;
;  Device names come from pci.ids, the PCI ID database (https://pci-ids.ucw.cz),
;  read from the current folder, the root of the drive or /programs. Without
;  it the numeric IDs are shown.
;
;  Everything here only reads hardware: PCI configuration space through the
;  standard ports 0xCF8/0xCFC, the CPUID instruction, and the ACPI and SMBIOS
;  tables the firmware left in memory.
; =============================================================================
%include "asmos.inc"

LINE_MAX equ 400

    mov [args], rsi
    api TEXT_SIZE
    mov [cols], eax
    sub edx, 2
    mov [page_rows], edx

    mov byte [want], 15         ; cpu | pci | acpi | smbios
    mov rsi, [args]
    cmp byte [rsi], 0
    je .go
    lea rdi, [w_cpu]
    call arg_is
    mov byte [want], 1
    je .go
    lea rdi, [w_pci]
    call arg_is
    mov byte [want], 2
    je .go
    lea rdi, [w_acpi]
    call arg_is
    mov byte [want], 4
    je .go
    lea rdi, [w_smbios]
    call arg_is
    mov byte [want], 8
    je .go
    lea rdi, [s_usage]
    api PUTS
    mov eax, 1
    ret
.go:
    test byte [want], 1
    jz .no_cpu
    call cpu_section
.no_cpu:
    test byte [want], 8
    jz .no_smbios
    call smbios_section
.no_smbios:
    test byte [want], 2
    jz .no_pci
    call pci_section
.no_pci:
    test byte [want], 4
    jz .no_acpi
    call acpi_section
.no_acpi:
    xor eax, eax
    ret

; ZF=1 if the argument at RSI is the word at RDI
arg_is:
    push rsi
    push rdi
.l:
    mov al, [rdi]
    test al, al
    jz .end
    mov ah, [rsi]
    or ah, 0x20                 ; ignore case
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
;  Output: lines are built in a buffer, then printed and counted for paging
; =============================================================================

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
    jz .done
    call out_c
    jmp .l
.done:
    pop rsi
    pop rax
    ret

out_name:                       ; RSI = text ending at a newline or zero
    push rax
    push rsi
.l:
    lodsb
    test al, al
    jz .done
    cmp al, 10
    je .done
    cmp al, 13
    je .done
    call out_c
    jmp .l
.done:
    pop rsi
    pop rax
    ret

out_hex:                        ; RAX = value, ECX = digits (no prefix)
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

out_addr:                       ; RAX -> "0x" + at least 8 hex digits
    push rcx
    push rax
    mov al, '0'
    call out_c
    mov al, 'x'
    call out_c
    pop rax
    mov ecx, 8
    push rax
    shr rax, 32
    jz .short
    mov ecx, 16
    test eax, 0xFFFF0000
    jnz .short
    mov ecx, 12
.short:
    pop rax
    call out_hex
    pop rcx
    ret

out_hex0x:                      ; RAX, ECX digits -> "0x...."
    push rax
    mov al, '0'
    call out_c
    mov al, 'x'
    call out_c
    pop rax
    jmp out_hex

out_dec:                        ; RAX = unsigned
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
    test rax, rax
    jnz .div
.out:
    pop rax
    add al, '0'
    call out_c
    loop .out
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

out_chars:                      ; RSI = text, ECX = count (trailing spaces dropped)
    push rax
    push rcx
.trim:
    test ecx, ecx
    jz .done
    cmp byte [rsi + rcx - 1], ' '
    jne .copy
    dec ecx
    jmp .trim
.copy:
    push rsi
.l:
    lodsb
    call out_c
    loop .l
    pop rsi
.done:
    pop rcx
    pop rax
    ret

; Print the line (in colour line_color) and keep count for paging
emit:
    push rax
    push rcx
    push rdx
    push rdi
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
    mov dword [line_color], 0xD8DEE9
    mov eax, [lpos]             ; a long line wraps over several rows
    mov dword [lpos], 0
    test eax, eax
    jz .one
    dec eax
    xor edx, edx
    div dword [cols]
    inc eax
    jmp .count
.one:
    mov eax, 1
.count:
    add [lines], eax
    mov eax, [lines]
    cmp eax, [page_rows]
    jb .done
    lea rdi, [s_more]           ; full screen: wait for a key
    api PUTS
    api GETKEY
    cmp al, 'q'
    je .quit
    api CLEAR_TEXT
    mov dword [lines], 0
.done:
    pop rdi
    pop rdx
    pop rcx
    pop rax
    ret
.quit:
    mov rdi, 10
    api PUTC
    xor edi, edi
    api EXIT

title:                          ; RSI = section title
    mov dword [line_color], 0xFFD166
    call out_s
    jmp emit

; =============================================================================
;  CPU
; =============================================================================
cpu_section:
    lea rsi, [s_t_cpu]
    call title
    mov eax, 0x80000000         ; brand string (leaves 0x80000002-4)
    cpuid
    cmp eax, 0x80000004
    jb .no_brand
    lea rdi, [brand]
    mov esi, 0x80000002
.brand:
    mov eax, esi
    cpuid
    mov [rdi], eax
    mov [rdi + 4], ebx
    mov [rdi + 8], ecx
    mov [rdi + 12], edx
    add rdi, 16
    inc esi
    cmp esi, 0x80000004
    jbe .brand
    lea rsi, [s_indent]
    call out_s
    lea rsi, [brand]
.skip:
    cmp byte [rsi], ' '
    jne .print
    inc rsi
    jmp .skip
.print:
    call out_s
    call emit
.no_brand:
    xor eax, eax                ; vendor
    cpuid
    mov [vendor], ebx
    mov [vendor + 4], edx
    mov [vendor + 8], ecx
    lea rsi, [s_cpu_vendor]
    call out_s
    lea rsi, [vendor]
    call out_s
    mov eax, 1                  ; family / model / stepping
    cpuid
    mov r8d, eax
    mov r9d, ebx
    mov r10d, ecx
    mov r11d, edx
    mov eax, r8d
    shr eax, 8
    and eax, 15
    mov r12d, eax               ; family
    mov eax, r8d
    shr eax, 4
    and eax, 15
    mov r13d, eax               ; model
    cmp r12d, 15
    jne .not15
    mov eax, r8d
    shr eax, 20
    and eax, 0xFF
    add r12d, eax
.not15:
    cmp r12d, 6
    jb .model_done
    mov eax, r8d
    shr eax, 16
    and eax, 15
    shl eax, 4
    add r13d, eax
.model_done:
    lea rsi, [s_family]
    call out_s
    mov eax, r12d
    call out_dec
    lea rsi, [s_model]
    call out_s
    mov eax, r13d
    call out_dec
    lea rsi, [s_stepping]
    call out_s
    mov eax, r8d
    and eax, 15
    call out_dec
    call emit
    bt r11d, 28                 ; logical processors per package
    jnc .no_count
    lea rsi, [s_threads]
    call out_s
    mov eax, r9d
    shr eax, 16
    and eax, 0xFF
    call out_dec
    call emit
.no_count:
    lea rsi, [s_features]       ; a few well-known features
    call out_s
    lea rbx, [feat1]
.f1:
    movzx ecx, byte [rbx]
    cmp ecx, 0xFF
    je .f1_done
    movzx edx, byte [rbx + 1]   ; 0 = EDX, 1 = ECX
    mov eax, r11d
    test edx, edx
    jz .reg
    mov eax, r10d
.reg:
    bt eax, ecx
    jnc .f1_next
    lea rsi, [rbx + 2]
    call out_s
    mov al, ' '
    call out_c
.f1_next:
    add rbx, 10
    jmp .f1
.f1_done:
    xor eax, eax
    cpuid
    cmp eax, 7
    jb .feat_end
    mov eax, 7
    xor ecx, ecx
    cpuid
    bt ebx, 5
    jnc .no_avx2
    lea rsi, [s_avx2]
    call out_s
.no_avx2:
    bt ebx, 16
    jnc .feat_end
    lea rsi, [s_avx512]
    call out_s
.feat_end:
    call emit
    bt r10d, 31                 ; hypervisor present
    jnc .done
    lea rsi, [s_vm]
    call out_s
    call emit
.done:
    jmp emit                    ; blank line

; =============================================================================
;  PCI
; =============================================================================

; EAX = bus << 16 | device << 11 | function << 8 | offset -> EAX = dword
cfg_read:
    push rdx
    pushfq
    cli                         ; the address/data port pair must not be split
    and eax, 0x00FFFFFC
    or eax, 0x80000000
    mov dx, 0xCF8
    out dx, eax
    mov dx, 0xCFC
    in eax, dx
    popfq
    pop rdx
    ret

pci_section:
    lea rsi, [s_t_pci]
    call title
    lea rdi, [s_ids_name]       ; pci.ids: current folder, root, /programs
    api LOAD_FILE
    test rax, rax
    jnz .ids
    lea rdi, [s_ids_root]
    api LOAD_FILE
    test rax, rax
    jnz .ids
    lea rdi, [s_ids_progs]
    api LOAD_FILE
    test rax, rax
    jnz .ids
    lea rsi, [s_no_ids]
    call out_s
    call emit
    jmp .scan
.ids:
    mov [ids], rax
    call find_class_section
.scan:
    xor r12d, r12d              ; bus
.bus:
    xor r13d, r13d              ; device
.dev:
    mov eax, r12d
    shl eax, 16
    mov ecx, r13d
    shl ecx, 11
    or eax, ecx
    mov r14d, eax               ; bus/device address, function 0
    call cfg_read
    cmp ax, 0xFFFF
    je .next_dev
    mov eax, r14d               ; multi-function device?
    or eax, 0x0C
    call cfg_read
    shr eax, 16
    and eax, 0x80
    mov ebx, 1
    test eax, eax
    jz .funcs
    mov ebx, 8
.funcs:
    xor ecx, ecx
.fn:
    push rcx
    push rbx
    mov eax, ecx
    shl eax, 8
    or eax, r14d
    mov [cur], eax
    call cfg_read
    cmp ax, 0xFFFF
    je .skip_fn
    call show_device
    inc dword [dev_count]
.skip_fn:
    pop rbx
    pop rcx
    inc ecx
    cmp ecx, ebx
    jb .fn
.next_dev:
    inc r13d
    cmp r13d, 32
    jb .dev
    inc r12d
    cmp r12d, 256
    jb .bus
    mov eax, [dev_count]
    call out_dec
    lea rsi, [s_devices]
    call out_s
    call emit
    jmp emit

; Read config register EDX of the current function
cur_read:
    mov eax, [cur]
    or eax, edx
    jmp cfg_read

show_device:
    xor edx, edx
    call cur_read
    mov [vid], ax
    shr eax, 16
    mov [did], ax
    mov edx, 0x08
    call cur_read
    mov [classreg], eax
    mov edx, 0x0C
    call cur_read
    shr eax, 16
    and eax, 0x7F
    mov [hdr], al

    ; line 1: address, class
    mov dword [line_color], 0x7FDBFF
    mov eax, [cur]
    shr eax, 16
    and eax, 0xFF
    mov ecx, 2
    call out_hex
    mov al, ':'
    call out_c
    mov eax, [cur]
    shr eax, 11
    and eax, 31
    mov ecx, 2
    call out_hex
    mov al, '.'
    call out_c
    mov eax, [cur]
    shr eax, 8
    and eax, 7
    mov ecx, 1
    call out_hex
    lea rsi, [s_two]
    call out_s
    call out_class
    lea rsi, [s_open]
    call out_s
    mov eax, [classreg]
    shr eax, 16
    mov ecx, 4
    call out_hex
    mov al, ']'
    call out_c
    call emit

    ; line 2: vendor, device, IDs
    lea rsi, [s_indent9]
    call out_s
    movzx eax, word [vid]
    call find_vendor
    jc .no_vendor
    mov rbx, rsi                ; vendor line
    add rsi, 4
    call skip_sp
    call out_name
    mov al, ' '
    call out_c
    mov rsi, rbx
    movzx eax, word [did]
    call find_device
    jc .no_device
    mov [dev_line], rsi
    add rsi, 5
    call skip_sp
    call out_name
    jmp .ids
.no_vendor:
    lea rsi, [s_unknown_vendor]
    call out_s
.no_device:
    mov qword [dev_line], 0
    lea rsi, [s_unknown_device]
    call out_s
.ids:
    lea rsi, [s_open]
    call out_s
    movzx eax, word [vid]
    mov ecx, 4
    call out_hex
    mov al, ':'
    call out_c
    movzx eax, word [did]
    call out_hex
    lea rsi, [s_rev]
    call out_s
    movzx eax, byte [classreg]
    mov ecx, 2
    call out_hex
    mov al, ')'
    call out_c
    call emit

    ; line 3: subsystem (ordinary devices only)
    cmp byte [hdr], 0
    jne .resources
    mov edx, 0x2C
    call cur_read
    mov r8d, eax
    cmp ax, 0
    je .resources
    cmp ax, 0xFFFF
    je .resources
    lea rsi, [s_subsys]
    call out_s
    mov rsi, [dev_line]
    test rsi, rsi
    jz .sub_vendor
    movzx eax, r8w
    mov edx, r8d
    shr edx, 16
    call find_subsys
    jc .sub_vendor
    add rsi, 11
    call skip_sp
    call out_name
    jmp .sub_ids
.sub_vendor:                    ; at least name the subsystem's vendor
    movzx eax, r8w
    call find_vendor
    jc .sub_ids
    add rsi, 4
    call skip_sp
    call out_name
.sub_ids:
    lea rsi, [s_open]
    call out_s
    movzx eax, r8w
    mov ecx, 4
    call out_hex
    mov al, ':'
    call out_c
    mov eax, r8d
    shr eax, 16
    call out_hex
    mov al, ']'
    call out_c
    call emit

.resources:                     ; line 4: memory, I/O ports, IRQ, bridges
    lea rsi, [s_indent9]
    call out_s
    mov byte [sep], 0
    mov ebx, 6                  ; BARs: 6 for devices, 2 for bridges
    cmp byte [hdr], 0
    je .bars
    mov ebx, 2
    cmp byte [hdr], 1
    je .bars
    xor ebx, ebx
.bars:
    xor r9d, r9d
.bar:
    cmp r9d, ebx
    jae .bars_done
    lea edx, [r9d * 4 + 0x10]
    call cur_read
    mov r10d, eax
    inc r9d
    test eax, eax
    jz .bar
    test eax, 1
    jnz .io
    mov r11d, eax               ; memory BAR
    mov eax, eax
    and eax, 0xFFFFFFF0
    mov rcx, rax
    mov eax, r11d
    shr eax, 1
    and eax, 3
    cmp eax, 2
    jne .mem32
    lea edx, [r9d * 4 + 0x10]   ; 64-bit: upper half in the next BAR
    call cur_read
    shl rax, 32
    or rcx, rax
    inc r9d
.mem32:
    test rcx, rcx
    jz .bar
    call separator
    lea rsi, [s_mem]
    call out_s
    mov rax, rcx
    call out_addr
    mov eax, r11d               ; " (64-bit, prefetchable)" as applicable
    shr eax, 1
    and eax, 3
    cmp eax, 2
    jne .not64
    lea rsi, [s_64]
    call out_s
    test r11d, 8
    jz .close
    lea rsi, [s_prefetch2]
    call out_s
    jmp .close
.not64:
    test r11d, 8
    jz .bar
    lea rsi, [s_prefetch]
    call out_s
.close:
    mov al, ')'
    call out_c
    jmp .bar
.io:
    and eax, 0xFFFC
    jz .bar
    call separator
    lea rsi, [s_io]
    call out_s
    mov ecx, 4
    call out_hex0x
    jmp .bar
.bars_done:
    mov edx, 0x3C               ; interrupt line / pin
    call cur_read
    test ah, ah
    jz .no_irq
    cmp al, 0xFF
    je .no_irq
    cmp al, 0
    je .no_irq
    call separator
    lea rsi, [s_irq]
    call out_s
    movzx eax, al
    call out_dec
.no_irq:
    cmp byte [hdr], 1           ; PCI-to-PCI bridge: which buses are behind it
    jne .no_bridge
    mov edx, 0x18
    call cur_read
    mov r8d, eax
    call separator
    lea rsi, [s_bridge]
    call out_s
    mov eax, r8d
    shr eax, 8
    and eax, 0xFF
    mov ecx, 2
    call out_hex
    mov al, '-'
    call out_c
    mov eax, r8d
    shr eax, 16
    and eax, 0xFF
    call out_hex
.no_bridge:
    cmp byte [sep], 0
    jne .emit4
    lea rsi, [s_no_res]
    call out_s
.emit4:
    jmp emit

separator:
    cmp byte [sep], 0
    je .first
    push rsi
    lea rsi, [s_comma]
    call out_s
    pop rsi
.first:
    mov byte [sep], 1
    ret

; Class name: subclass name if known, else class name, else "Class xx"
out_class:
    push rax
    push rsi
    mov eax, [classreg]
    shr eax, 24
    call find_class
    jc .unknown
    mov rbx, rsi
    mov eax, [classreg]
    shr eax, 16
    and eax, 0xFF
    call find_subclass
    jc .class_only
    add rsi, 3
    call skip_sp
    call out_name
    jmp .done
.class_only:
    lea rsi, [rbx + 4]
    call skip_sp
    call out_name
    jmp .done
.unknown:
    lea rsi, [s_class]
    call out_s
    mov eax, [classreg]
    shr eax, 24
    mov ecx, 2
    call out_hex
.done:
    pop rsi
    pop rax
    ret

; =============================================================================
;  pci.ids lookups (the file is plain text, one entry per line)
; =============================================================================

next_line:                      ; RSI -> start of the following line
    push rax
.l:
    mov al, [rsi]
    test al, al
    jz .r
    inc rsi
    cmp al, 10
    jne .l
.r:
    pop rax
    ret

skip_sp:
    cmp byte [rsi], ' '
    je .s
    cmp byte [rsi], 9
    jne .r
.s:
    inc rsi
    jmp skip_sp
.r:
    ret

; RSI -> EDX = value of ECX hex digits. CF if not hex.
parse_hex:
    push rax
    push rcx
    push rsi
    xor edx, edx
.l:
    movzx eax, byte [rsi]
    sub eax, '0'
    cmp eax, 9
    jbe .digit
    sub eax, 'a' - '0'
    cmp eax, 5
    ja .bad
    add eax, 10
.digit:
    shl edx, 4
    or edx, eax
    inc rsi
    loop .l
    pop rsi
    pop rcx
    pop rax
    clc
    ret
.bad:
    pop rsi
    pop rcx
    pop rax
    stc
    ret

; EAX = vendor ID -> RSI = its line. CF if not found (or no pci.ids).
; Vendors are sorted, so the search stops early.
find_vendor:
    push rcx
    push rdx
    mov rsi, [ids]
    test rsi, rsi
    jz .nf
.l:
    mov cl, [rsi]
    test cl, cl
    jz .nf
    cmp cl, 'C'
    jne .not_class
    cmp byte [rsi + 1], ' '
    je .nf                      ; reached the class section
.not_class:
    push rcx
    mov ecx, 4
    call parse_hex
    pop rcx
    jc .next
    cmp byte [rsi + 4], ' '
    jne .next
    cmp edx, eax
    je .found
    ja .nf
.next:
    call next_line
    jmp .l
.found:
    pop rdx
    pop rcx
    clc
    ret
.nf:
    pop rdx
    pop rcx
    stc
    ret

; RSI = vendor line, EAX = device ID -> RSI = device line. CF if not found.
find_device:
    push rcx
    push rdx
.l:
    call next_line
    mov cl, [rsi]
    cmp cl, '#'
    je .l
    cmp cl, 9
    jne .nf                     ; next vendor: not listed
    cmp byte [rsi + 1], 9
    je .l                       ; a subsystem line
    inc rsi
    mov ecx, 4
    call parse_hex
    dec rsi
    jc .l
    cmp edx, eax
    jne .l
    pop rdx
    pop rcx
    clc
    ret
.nf:
    pop rdx
    pop rcx
    stc
    ret

; RSI = device line, EAX = subsystem vendor, EDX = subsystem device
; -> RSI = subsystem line. CF if not found.
find_subsys:
    push rbx
    push rcx
    push r8
    mov r8d, edx
.l:
    call next_line
    mov cl, [rsi]
    cmp cl, '#'
    je .l
    cmp cl, 9
    jne .nf
    cmp byte [rsi + 1], 9
    jne .nf                     ; next device
    add rsi, 2
    mov ecx, 4
    call parse_hex
    mov ebx, edx
    lea rsi, [rsi + 5]
    call parse_hex
    lea rsi, [rsi - 7]
    jc .l
    cmp ebx, eax
    jne .l
    cmp edx, r8d
    jne .l
    pop r8
    pop rcx
    pop rbx
    clc
    ret
.nf:
    pop r8
    pop rcx
    pop rbx
    stc
    ret

find_class_section:             ; remember where the "C xx" lines begin
    push rsi
    mov rsi, [ids]
.l:
    cmp byte [rsi], 0
    je .done
    cmp byte [rsi], 'C'
    jne .next
    cmp byte [rsi + 1], ' '
    jne .next
    mov [class_sec], rsi
    jmp .done
.next:
    call next_line
    jmp .l
.done:
    pop rsi
    ret

; EAX = class code -> RSI = "C xx" line. CF if not found.
find_class:
    push rcx
    push rdx
    mov rsi, [class_sec]
    test rsi, rsi
    jz .nf
.l:
    cmp byte [rsi], 0
    je .nf
    cmp byte [rsi], 'C'
    jne .next
    add rsi, 2
    mov ecx, 2
    call parse_hex
    lea rsi, [rsi - 2]
    jc .next
    cmp edx, eax
    je .found
.next:
    call next_line
    jmp .l
.found:
    pop rdx
    pop rcx
    clc
    ret
.nf:
    pop rdx
    pop rcx
    stc
    ret

; RSI = class line, EAX = subclass -> RSI = subclass line. CF if not found.
find_subclass:
    push rcx
    push rdx
.l:
    call next_line
    mov cl, [rsi]
    cmp cl, '#'
    je .l
    cmp cl, 9
    jne .nf
    cmp byte [rsi + 1], 9
    je .l                       ; a programming-interface line
    inc rsi
    mov ecx, 2
    call parse_hex
    dec rsi
    jc .l
    cmp edx, eax
    jne .l
    pop rdx
    pop rcx
    clc
    ret
.nf:
    pop rdx
    pop rcx
    stc
    ret

; =============================================================================
;  ACPI
; =============================================================================
acpi_section:
    lea rsi, [s_t_acpi]
    call title
    api SYSTEM_TABLE            ; find the RSDP in the UEFI configuration table
    mov rcx, [rax + 104]        ; number of entries
    mov rbx, [rax + 112]        ; entries: GUID (16 bytes) + pointer
    lea rsi, [acpi20_guid]
    call find_config
    jnc .rsdp
    lea rsi, [acpi10_guid]
    call find_config
    jnc .rsdp
    lea rsi, [s_no_acpi]
    call out_s
    jmp emit
.rsdp:
    mov r12, rax                ; RSDP
    mov rdx, 'RSD PTR '
    cmp [r12], rdx
    jne .bad
    lea rsi, [s_rsdp]
    call out_s
    mov rax, r12
    call out_addr
    lea rsi, [s_revision]
    call out_s
    movzx eax, byte [r12 + 15]
    call out_dec
    lea rsi, [s_oem]
    call out_s
    lea rsi, [r12 + 9]
    mov ecx, 6
    call out_chars
    call emit

    mov r13d, 4                 ; RSDT has 4-byte entries, XSDT 8-byte
    mov eax, [r12 + 16]
    mov r14, rax
    cmp byte [r12 + 15], 2
    jb .have_root
    mov rax, [r12 + 24]
    test rax, rax
    jz .have_root
    mov r14, rax
    mov r13d, 8
.have_root:
    test r14, r14
    jz .bad
    mov ecx, [r14 + 4]          ; entries = (length - 36) / size
    sub ecx, 36
    jb .bad
    mov eax, ecx
    xor edx, edx
    div r13d
    mov [tbl_count], eax
    lea rsi, [s_tables]
    call out_s
    mov rax, r14
    call out_addr
    lea rsi, [s_tables2]
    call out_s
    mov eax, [tbl_count]
    call out_dec
    lea rsi, [s_tables3]
    call out_s
    call emit
    lea rsi, [s_tbl_head]
    call out_s
    call emit

    xor ebx, ebx                ; list every table
.list:
    cmp ebx, [tbl_count]
    jae .listed
    call table_ptr
    test rax, rax
    jz .list_next
    call table_line
    cmp dword [rax], 'FACP'     ; the FADT points at the DSDT and FACS,
    jne .list_next              ; which are not in the root table
    mov rdx, rax
    mov eax, [rdx + 40]         ; DSDT
    cmp dword [rdx + 4], 148
    jb .dsdt32
    mov rcx, [rdx + 140]        ; X_DSDT
    test rcx, rcx
    jz .dsdt32
    mov rax, rcx
.dsdt32:
    test rax, rax
    jz .list_next
    call table_line
.list_next:
    inc ebx
    jmp .list
.listed:
    call emit

    xor ebx, ebx                ; decode the useful ones
.decode:
    cmp ebx, [tbl_count]
    jae .done
    call table_ptr
    test rax, rax
    jz .decode_next
    mov rdx, rax
    mov eax, [rdx]
    cmp eax, 'FACP'
    jne .not_fadt
    call show_fadt
.not_fadt:
    cmp eax, 'APIC'
    jne .not_madt
    call show_madt
.not_madt:
    cmp eax, 'MCFG'
    jne .not_mcfg
    call show_mcfg
.not_mcfg:
    cmp eax, 'HPET'
    jne .decode_next
    call show_hpet
.decode_next:
    inc ebx
    jmp .decode
.done:
    lea rsi, [s_dsdt_note]
    call out_s
    jmp emit
.bad:
    lea rsi, [s_bad_acpi]
    call out_s
    jmp emit

; RBX = entry number -> RAX = table address (R14 = root table, R13D = size)
table_ptr:
    lea rax, [r14 + 36]
    cmp r13d, 8
    je .x
    mov eax, [rax + rbx * 4]
    ret
.x:
    mov rax, [rax + rbx * 8]
    ret

; RAX = table -> "  SIGN  address  length  OEM table ID"
table_line:
    push rax
    push rcx
    push rsi
    mov rcx, rax
    lea rsi, [s_indent]
    call out_s
    mov rsi, rcx
    mov ecx, 4
    call out_chars_raw
    lea rsi, [s_two]
    call out_s
    mov rax, rsi
    mov rax, [rsp + 16]
    call out_addr
    lea rsi, [s_two]
    call out_s
    mov rax, [rsp + 16]
    mov eax, [rax + 4]
    call out_dec
    lea rsi, [s_bytes]
    call out_s
    mov rsi, [rsp + 16]
    add rsi, 10                 ; OEM ID (6) + OEM table ID (8)
    mov ecx, 6
    call out_chars
    mov al, ' '
    call out_c
    add rsi, 6
    mov ecx, 8
    call out_chars
    call emit
    pop rsi
    pop rcx
    pop rax
    ret

out_chars_raw:                  ; RSI, ECX: exactly ECX characters
    push rax
    push rcx
    push rsi
.l:
    lodsb
    call out_c
    loop .l
    pop rsi
    pop rcx
    pop rax
    ret

; RSI = GUID, RBX = configuration table, RCX = entries -> RAX = pointer
find_config:
    push rbx
    push rcx
    push rdx
.l:
    test rcx, rcx
    jz .nf
    mov rax, [rbx]
    cmp rax, [rsi]
    jne .next
    mov rax, [rbx + 8]
    cmp rax, [rsi + 8]
    jne .next
    mov rax, [rbx + 16]
    pop rdx
    pop rcx
    pop rbx
    clc
    ret
.next:
    add rbx, 24
    dec rcx
    jmp .l
.nf:
    pop rdx
    pop rcx
    pop rbx
    stc
    ret

; Print "label 0x<port>" if the port is not zero (EAX = port, RSI = label)
port_item:
    test eax, eax
    jz .ret
    call separator
    call out_s
    mov ecx, 4
    push rax
    call out_hex0x
    pop rax
.ret:
    ret

show_fadt:                      ; RDX = FADT
    push rax
    lea rsi, [s_fadt]
    mov dword [line_color], 0x7FDBFF
    call out_s
    call emit
    lea rsi, [s_indent4]
    call out_s
    mov byte [sep], 0
    call separator
    lea rsi, [s_sci]
    call out_s
    movzx eax, word [rdx + 46]
    call out_dec
    mov eax, [rdx + 48]
    lea rsi, [s_smi]
    call port_item
    mov eax, [rdx + 56]
    lea rsi, [s_pm1a_evt]
    call port_item
    mov eax, [rdx + 64]
    lea rsi, [s_pm1a_cnt]
    call port_item
    mov eax, [rdx + 76]
    lea rsi, [s_pm_tmr]
    call port_item
    call emit
    cmp dword [rdx + 4], 129    ; reset register (ACPI 2.0+)
    jb .no_reset
    mov rax, [rdx + 120]
    test rax, rax
    jz .no_reset
    lea rsi, [s_reset]
    call out_s
    cmp byte [rdx + 116], 1     ; 1 = I/O space, otherwise memory
    jne .reset_mem
    lea rsi, [s_io_port]
    call out_s
    mov rax, [rdx + 120]
    mov ecx, 4
    call out_hex0x
    jmp .reset_value
.reset_mem:
    lea rsi, [s_memory_at]
    call out_s
    mov rax, [rdx + 120]
    call out_addr
.reset_value:
    lea rsi, [s_value]
    call out_s
    movzx eax, byte [rdx + 128]
    mov ecx, 2
    call out_hex0x
    call emit
.no_reset:
    bt dword [rdx + 112], 20    ; hardware-reduced ACPI
    jnc .done
    lea rsi, [s_hw_reduced]
    call out_s
    call emit
.done:
    pop rax
    ret

show_madt:                      ; RDX = MADT
    push rax
    push rbx
    push r8
    push r9
    push r10
    lea rsi, [s_madt]
    mov dword [line_color], 0x7FDBFF
    call out_s
    call emit
    xor r9d, r9d                ; enabled processors
    mov r10d, [rdx + 36]        ; local APIC address
    mov r8d, 44
.count:
    cmp r8d, [rdx + 4]
    jae .counted
    movzx eax, byte [rdx + r8]
    movzx ecx, byte [rdx + r8 + 1]
    cmp ecx, 2
    jb .counted
    cmp eax, 0                  ; processor local APIC
    jne .not_lapic
    test byte [rdx + r8 + 4], 1
    jz .next_count
    inc r9d
.not_lapic:
    cmp eax, 9                  ; processor local x2APIC
    jne .next_count
    test byte [rdx + r8 + 8], 1
    jz .next_count
    inc r9d
.next_count:
    add r8d, ecx
    jmp .count
.counted:
    lea rsi, [s_indent4]
    call out_s
    mov eax, r9d
    call out_dec
    lea rsi, [s_cpus]
    call out_s
    mov eax, r10d
    call out_addr
    call emit
    mov r8d, 44                 ; I/O APICs and interrupt overrides
.list:
    cmp r8d, [rdx + 4]
    jae .done
    movzx eax, byte [rdx + r8]
    movzx ecx, byte [rdx + r8 + 1]
    cmp ecx, 2
    jb .done
    cmp eax, 1
    jne .not_ioapic
    lea rsi, [s_ioapic]
    call out_s
    movzx eax, byte [rdx + r8 + 2]
    call out_dec
    lea rsi, [s_at]
    call out_s
    mov eax, [rdx + r8 + 4]
    call out_addr
    lea rsi, [s_gsi_base]
    call out_s
    mov eax, [rdx + r8 + 8]
    call out_dec
    call emit
    jmp .next
.not_ioapic:
    cmp eax, 2
    jne .next
    lea rsi, [s_override]
    call out_s
    movzx eax, byte [rdx + r8 + 3]
    call out_dec
    lea rsi, [s_to_gsi]
    call out_s
    mov eax, [rdx + r8 + 4]
    call out_dec
    movzx eax, word [rdx + r8 + 8] ; polarity / trigger
    test eax, eax
    jz .ov_done
    mov ebx, eax
    and ebx, 3
    lea rsi, [s_active_high]
    cmp ebx, 1
    je .pol
    lea rsi, [s_active_low]
    cmp ebx, 3
    jne .trig
.pol:
    call out_s
.trig:
    shr eax, 2
    and eax, 3
    lea rsi, [s_edge]
    cmp eax, 1
    je .tr
    lea rsi, [s_level]
    cmp eax, 3
    jne .ov_done
.tr:
    call out_s
.ov_done:
    call emit
.next:
    add r8d, ecx
    jmp .list
.done:
    pop r10
    pop r9
    pop r8
    pop rbx
    pop rax
    ret

show_mcfg:                      ; RDX = MCFG
    push rax
    push r8
    lea rsi, [s_mcfg]
    mov dword [line_color], 0x7FDBFF
    call out_s
    call emit
    mov r8d, 44
.l:
    lea eax, [r8d + 16]
    cmp eax, [rdx + 4]
    ja .done
    lea rsi, [s_ecam]
    call out_s
    mov rax, [rdx + r8]
    call out_addr
    lea rsi, [s_segment]
    call out_s
    movzx eax, word [rdx + r8 + 8]
    call out_dec
    lea rsi, [s_buses]
    call out_s
    movzx eax, byte [rdx + r8 + 10]
    call out_dec
    mov al, '-'
    call out_c
    movzx eax, byte [rdx + r8 + 11]
    call out_dec
    call emit
    add r8d, 16
    jmp .l
.done:
    pop r8
    pop rax
    ret

show_hpet:                      ; RDX = HPET
    push rax
    lea rsi, [s_hpet]
    mov dword [line_color], 0x7FDBFF
    call out_s
    mov rax, [rdx + 44]
    call out_addr
    call emit
    pop rax
    ret

; =============================================================================
;  SMBIOS: computer, motherboard, BIOS, processors and memory modules
;
;  The firmware publishes a table of structures. Each has a type, a length
;  and a handle, followed by its text strings (each zero-terminated, the
;  list ended by an extra zero); fields refer to strings by number.
; =============================================================================
smbios_section:
    lea rsi, [s_t_smbios]
    call title
    api SYSTEM_TABLE
    mov rcx, [rax + 104]
    mov rbx, [rax + 112]
    lea rsi, [smbios3_guid]     ; prefer the 64-bit SMBIOS 3 entry point
    call find_config
    jnc .v3
    lea rsi, [smbios_guid]
    call find_config
    jnc .v2
    lea rsi, [s_no_smbios]
    call out_s
    call emit
    jmp emit
.v3:
    cmp dword [rax], '_SM3'
    jne .bad
    movzx ecx, byte [rax + 7]
    mov [smb_major], cl
    movzx ecx, byte [rax + 8]
    mov [smb_minor], cl
    mov rdx, [rax + 16]         ; table address
    mov ecx, [rax + 12]         ; maximum table size
    jmp .have
.v2:
    cmp dword [rax], '_SM_'
    jne .bad
    movzx ecx, byte [rax + 6]
    mov [smb_major], cl
    movzx ecx, byte [rax + 7]
    mov [smb_minor], cl
    mov edx, [rax + 24]
    movzx ecx, word [rax + 22]
.have:
    test rdx, rdx
    jz .bad
    mov [smb_base], rdx
    add rcx, rdx
    mov [smb_end], rcx
    lea rsi, [s_smb_version]
    call out_s
    movzx eax, byte [smb_major]
    call out_dec
    mov al, '.'
    call out_c
    movzx eax, byte [smb_minor]
    call out_dec
    lea rsi, [s_smb_at]
    call out_s
    mov rax, [smb_base]
    call out_addr
    call emit
    lea rsi, [smb_order]        ; one pass over the table per type, in order
.pass:
    movzx eax, byte [rsi]
    cmp eax, 0xFF
    je .passes_done
    call smb_pass
    inc rsi
    jmp .pass
.passes_done:
    jmp emit
.bad:
    lea rsi, [s_bad_smbios]
    call out_s
    call emit
    jmp emit

; EAX = structure type: call its printer for every structure of that type
smb_pass:
    push rax
    push rbx
    push rcx
    push rsi
    mov [smb_type], al
    cmp eax, 17                 ; memory modules: count them as we go
    jne .start
    mov qword [mem_total], 0
    mov dword [mem_used], 0
    mov dword [mem_slots], 0
.start:
    mov rbx, [smb_base]
.l:
    lea rax, [rbx + 4]
    cmp rax, [smb_end]
    ja .done
    movzx ecx, byte [rbx + 1]   ; formatted length
    cmp ecx, 4
    jb .done
    cmp byte [rbx], 127         ; end-of-table structure
    je .done
    mov al, [rbx]
    cmp al, [smb_type]
    jne .next
    push rcx
    call smb_print
    pop rcx
.next:
    lea rsi, [rbx + rcx]        ; skip the strings: up to a double zero
.z:
    cmp rsi, [smb_end]
    jae .done
    cmp word [rsi], 0
    je .found
    inc rsi
    jmp .z
.found:
    lea rbx, [rsi + 2]
    jmp .l
.done:
    cmp byte [smb_type], 17
    jne .ret
    cmp dword [mem_slots], 0
    je .ret
    lea rsi, [s_installed]      ; memory summary after the module list
    call out_s
    mov rax, [mem_total]
    call out_mb
    lea rsi, [s_in]
    call out_s
    mov eax, [mem_used]
    call out_dec
    lea rsi, [s_of]
    call out_s
    mov eax, [mem_slots]
    call out_dec
    lea rsi, [s_slots_used]
    call out_s
    call emit
.ret:
    pop rsi
    pop rcx
    pop rbx
    pop rax
    ret

smb_print:                      ; RBX = structure
    movzx eax, byte [rbx]
    cmp eax, 0
    je smb_bios
    cmp eax, 1
    je smb_system
    cmp eax, 2
    je smb_board
    cmp eax, 3
    je smb_chassis
    cmp eax, 4
    je smb_cpu
    cmp eax, 16
    je smb_memarray
    cmp eax, 17
    je smb_memdev
    ret

; ECX = offset of a string number in structure RBX -> RSI = string, or 0
smb_string:
    push rax
    push rdx
    xor esi, esi
    movzx edx, byte [rbx + 1]
    cmp ecx, edx                ; field not present in this version
    jae .ret
    movzx eax, byte [rbx + rcx]
    test eax, eax
    jz .ret                     ; string 0 = none
    lea rsi, [rbx + rdx]
.walk:
    dec eax
    jz .check
.skip:
    cmp rsi, [smb_end]
    jae .none
    cmp byte [rsi], 0
    je .next
    inc rsi
    jmp .skip
.next:
    inc rsi
    cmp byte [rsi], 0           ; end of the string list
    je .none
    jmp .walk
.check:
    cmp byte [rsi], 0
    jne .ret
.none:
    xor esi, esi
.ret:
    pop rdx
    pop rax
    ret

; ECX = offset of a string number: print the string (trailing spaces
; dropped). CF=1 if there is none.
smb_field:
    push rsi
    push rcx
    call smb_string
    test rsi, rsi
    jz .none
    xor ecx, ecx
.len:
    cmp byte [rsi + rcx], 0
    je .print
    inc ecx
    jmp .len
.print:
    call out_chars
    pop rcx
    pop rsi
    clc
    ret
.none:
    pop rcx
    pop rsi
    stc
    ret

; Like smb_field, but with a leading separator (RSI = text) if present
smb_field_sep:
    push rsi
    push rcx
    call smb_string
    test rsi, rsi
    pop rcx
    pop rsi
    jz .none
    call out_s
    jmp smb_field
.none:
    stc
    ret

smb_label:                      ; RSI = "  Label       "
    call out_s
    ret

smb_system:                     ; type 1
    lea rsi, [s_l_computer]
    call smb_label
    mov ecx, 4                  ; manufacturer, product
    call smb_field
    lea rsi, [s_space]
    mov ecx, 5
    call smb_field_sep
    lea rsi, [s_version_sep]
    mov ecx, 6
    call smb_field_sep
    call emit
    mov ecx, 0x1A               ; family (SMBIOS 2.4+)
    call smb_string
    test rsi, rsi
    jz .serial
    lea rsi, [s_l_family]
    call smb_label
    mov ecx, 0x1A
    call smb_field
    lea rsi, [s_sku]
    mov ecx, 0x19
    call smb_field_sep
    call emit
.serial:
    mov ecx, 7
    call smb_string
    test rsi, rsi
    jz .done
    lea rsi, [s_l_serial]
    call smb_label
    mov ecx, 7
    call smb_field
    call emit
.done:
    ret

smb_board:                      ; type 2
    lea rsi, [s_l_board]
    call smb_label
    mov ecx, 4
    call smb_field
    lea rsi, [s_space]
    mov ecx, 5
    call smb_field_sep
    lea rsi, [s_version_sep]
    mov ecx, 6
    call smb_field_sep
    call emit
    ret

smb_chassis:                    ; type 3
    lea rsi, [s_l_chassis]
    call smb_label
    movzx eax, byte [rbx + 5]
    and eax, 0x7F
    lea rsi, [chassis_names]
    call lookup_name
    jnc .named
    lea rsi, [s_type]
    call out_s
    call out_dec
    jmp .maker
.named:
    call out_s
.maker:
    lea rsi, [s_by]
    mov ecx, 4
    call smb_field_sep
    call emit
    ret

smb_bios:                       ; type 0
    lea rsi, [s_l_bios]
    call smb_label
    mov ecx, 4                  ; vendor, version
    call smb_field
    lea rsi, [s_space]
    mov ecx, 5
    call smb_field_sep
    lea rsi, [s_dated]
    mov ecx, 8
    call smb_field_sep
    cmp byte [rbx + 1], 0x16    ; BIOS release major/minor (2.4+)
    jb .done
    cmp byte [rbx + 0x14], 0xFF
    je .done
    lea rsi, [s_bios_rel]
    call out_s
    movzx eax, byte [rbx + 0x14]
    call out_dec
    mov al, '.'
    call out_c
    movzx eax, byte [rbx + 0x15]
    call out_dec
    mov al, ')'
    call out_c
.done:
    call emit
    ret

smb_cpu:                        ; type 4
    lea rsi, [s_l_cpu]
    call smb_label
    mov ecx, 4                  ; socket name
    call smb_field
    jc .no_socket
    lea rsi, [s_colon]
    call out_s
.no_socket:
    test byte [rbx + 0x18], 0x40 ; socket populated?
    jnz .populated
    lea rsi, [s_empty_socket]
    call out_s
    jmp emit
.populated:
    mov ecx, 0x10               ; version: usually the model name
    call smb_field
    jnc .speeds
    mov ecx, 7                  ; else the manufacturer
    call smb_field
.speeds:
    cmp byte [rbx + 1], 0x26    ; cores / threads (2.5+)
    jb .mhz
    movzx eax, byte [rbx + 0x23]
    test eax, eax
    jz .mhz
    lea rsi, [s_comma]
    call out_s
    call out_dec
    lea rsi, [s_cores]
    call out_s
    movzx eax, byte [rbx + 0x25]
    test eax, eax
    jz .mhz
    lea rsi, [s_slash]
    call out_s
    call out_dec
    lea rsi, [s_threads2]
    call out_s
.mhz:
    movzx eax, word [rbx + 0x14] ; maximum speed
    test eax, eax
    jz .done
    lea rsi, [s_comma]
    call out_s
    call out_dec
    lea rsi, [s_mhz_max]
    call out_s
.done:
    jmp emit

smb_memarray:                   ; type 16: the board's memory capacity
    cmp byte [rbx + 5], 3       ; "use" = system memory (not cache, flash...)
    jne .done
    lea rsi, [s_l_memory]
    call smb_label
    mov eax, [rbx + 7]          ; maximum capacity in KB
    cmp eax, 0x80000000
    jne .kb
    cmp byte [rbx + 1], 0x17
    jb .unknown
    mov rax, [rbx + 0x0F]       ; extended maximum, bytes
    shr rax, 20
    jmp .print
.kb:
    shr rax, 10                 ; -> MB
.print:
    lea rsi, [s_up_to]
    call out_s
    call out_mb
    lea rsi, [s_in]
    call out_s
    movzx eax, word [rbx + 0x0D]
    call out_dec
    lea rsi, [s_slots]
    cmp eax, 1
    jne .plural
    lea rsi, [s_slot1]
.plural:
    call out_s
    jmp emit
.unknown:
    lea rsi, [s_unknown_max]
    call out_s
    jmp emit
.done:
    ret

smb_memdev:                     ; type 17: one memory slot
    inc dword [mem_slots]
    lea rsi, [s_l_slot]
    call out_s
    mov ecx, 0x10               ; device locator ("DIMM A")
    call smb_field
    jnc .bank
    lea rsi, [s_slot]
    call out_s
    mov eax, [mem_slots]
    call out_dec
.bank:
    lea rsi, [s_paren_open]     ; bank locator ("BANK 0")
    mov ecx, 0x11
    call smb_field_sep
    jc .colon
    mov al, ')'
    call out_c
.colon:
    lea rsi, [s_colon]
    call out_s
    movzx eax, word [rbx + 0x0C] ; size
    test eax, eax
    jz .empty
    cmp eax, 0xFFFF
    je .unknown_size
    cmp eax, 0x7FFF
    jne .size16
    mov eax, [rbx + 0x1C]       ; extended size, MB
    jmp .mb
.size16:
    test eax, 0x8000            ; bit 15: size in KB
    jz .mb
    and eax, 0x7FFF
    shr eax, 10
.mb:
    add [mem_total], rax
    inc dword [mem_used]
    call out_mb
    jmp .type
.unknown_size:
    lea rsi, [s_unknown_size]
    call out_s
.type:
    movzx eax, byte [rbx + 0x12] ; memory type
    lea rsi, [memtype_names]
    call lookup_name
    jc .form
    mov al, ' '
    call out_c
    call out_s
.form:
    movzx eax, byte [rbx + 0x0E] ; form factor
    lea rsi, [form_names]
    call lookup_name
    jc .speed
    mov al, ' '
    call out_c
    call out_s
.speed:
    cmp byte [rbx + 1], 0x17
    jb .maker
    movzx eax, word [rbx + 0x15]
    test eax, eax
    jz .maker
    lea rsi, [s_comma]
    call out_s
    call out_dec
    lea rsi, [s_mts]
    call out_s
    cmp byte [rbx + 1], 0x22    ; configured (actual) speed, if different
    jb .maker
    movzx ecx, word [rbx + 0x20]
    test ecx, ecx
    jz .maker
    cmp ecx, eax
    je .maker
    lea rsi, [s_running]
    call out_s
    mov eax, ecx
    call out_dec
    mov al, ')'
    call out_c
.maker:
    lea rsi, [s_comma]
    mov ecx, 0x17               ; manufacturer, part number
    call smb_field_sep
    lea rsi, [s_space]
    mov ecx, 0x1A
    call smb_field_sep
    jmp emit
.empty:
    lea rsi, [s_empty]
    call out_s
    jmp emit

; RAX = megabytes -> "N GB" when a whole number of GB, else "N MB"
out_mb:
    push rax
    push rdx
    push rsi
    test rax, rax
    jz .mb
    test eax, 1023
    jnz .mb
    shr rax, 10
    call out_dec
    lea rsi, [s_gb]
    jmp .unit
.mb:
    call out_dec
    lea rsi, [s_mb]
.unit:
    call out_s
    pop rsi
    pop rdx
    pop rax
    ret

; EAX = code, RSI = table of (code byte, zero-terminated name), ending with
; 0xFF -> RSI = name. CF if not listed.
lookup_name:
    push rdx
    mov edx, eax
.l:
    cmp byte [rsi], 0xFF
    je .nf
    cmp [rsi], dl
    je .found
    inc rsi
.skip:
    cmp byte [rsi], 0
    je .end
    inc rsi
    jmp .skip
.end:
    inc rsi
    jmp .l
.found:
    inc rsi
    pop rdx
    clc
    ret
.nf:
    pop rdx
    stc
    ret

; =============================================================================
;  Data
; =============================================================================
hexd        db '0123456789ABCDEF'
w_cpu       db 'cpu', 0
w_pci       db 'pci', 0
w_acpi      db 'acpi', 0
w_smbios    db 'smbios', 0
s_usage     db 'Usage: run hwinfo.bin [cpu | smbios | pci | acpi]', 10, 0
s_more      db '-- more: press a key (q to quit) --', 0
s_t_cpu     db 'CPU', 0
s_t_pci     db 'PCI devices', 0
s_t_acpi    db 'ACPI', 0
s_indent    db '  ', 0
s_indent4   db '    ', 0
s_indent9   db '         ', 0
s_two       db '  ', 0
s_open      db ' [', 0
s_comma     db ', ', 0
s_cpu_vendor db '  Vendor ', 0
s_family    db ', family ', 0
s_model     db ', model ', 0
s_stepping  db ', stepping ', 0
s_threads   db '  Logical processors per package: ', 0
s_features  db '  Features: ', 0
s_avx2      db 'AVX2 ', 0
s_avx512    db 'AVX-512 ', 0
s_vm        db '  Running in a virtual machine (hypervisor present)', 0
feat1:                          ; bit, register (0 = EDX, 1 = ECX), name
    db 25, 0, 'SSE', 0, 0, 0, 0, 0
    db 26, 0, 'SSE2', 0, 0, 0, 0
    db 0, 1, 'SSE3', 0, 0, 0, 0
    db 9, 1, 'SSSE3', 0, 0, 0
    db 19, 1, 'SSE4.1', 0, 0
    db 20, 1, 'SSE4.2', 0, 0
    db 25, 1, 'AES', 0, 0, 0, 0, 0
    db 28, 1, 'AVX', 0, 0, 0, 0, 0
    db 0xFF
s_ids_name  db 'pci.ids', 0
s_ids_root  db '/pci.ids', 0
s_ids_progs db '/programs/pci.ids', 0
s_no_ids    db '  (pci.ids not found here, in / or in /programs: showing IDs only)', 0
s_devices   db ' PCI functions found.', 0
s_unknown_vendor db 'Unknown vendor ', 0
s_unknown_device db 'unknown device', 0
s_rev       db '] (rev ', 0
s_subsys    db '         Subsystem: ', 0
s_mem       db 'Memory ', 0
s_64        db ' (64-bit', 0
s_prefetch  db ' (prefetchable', 0
s_prefetch2 db ', prefetchable', 0
s_io        db 'I/O ports ', 0
s_irq       db 'IRQ ', 0
s_bridge    db 'Bridge to buses ', 0
s_no_res    db 'No memory, I/O ports or IRQ', 0
s_class     db 'Class ', 0
s_no_acpi   db '  No ACPI tables found.', 0
s_bad_acpi  db '  The ACPI tables look damaged.', 0
s_rsdp      db '  RSDP at ', 0
s_revision  db ', revision ', 0
s_oem       db ', OEM ', 0
s_tables    db '  Root table at ', 0
s_tables2   db ' lists ', 0
s_tables3   db ' tables:', 0
s_tbl_head  db '  Name  Address     Length       OEM', 0
s_bytes     db ' bytes  ', 0
s_fadt      db '  FADT - power management', 0
s_sci       db 'SCI interrupt ', 0
s_smi       db 'SMI command port ', 0
s_pm1a_evt  db 'PM1a event ports ', 0
s_pm1a_cnt  db 'PM1a control ports ', 0
s_pm_tmr    db 'PM timer port ', 0
s_reset     db '    Reset register: ', 0
s_io_port   db 'I/O port ', 0
s_memory_at db 'memory ', 0
s_value     db ', value ', 0
s_hw_reduced db '    Hardware-reduced ACPI (no legacy power-management ports)', 0
s_madt      db '  MADT - processors and interrupt controllers', 0
s_cpus      db ' processors enabled, local APIC at ', 0
s_ioapic    db '    I/O APIC ', 0
s_at        db ' at ', 0
s_gsi_base  db ', first interrupt ', 0
s_override  db '    IRQ ', 0
s_to_gsi    db ' is routed to interrupt ', 0
s_active_high db ', active high', 0
s_active_low  db ', active low', 0
s_edge      db ', edge', 0
s_level     db ', level', 0
s_mcfg      db '  MCFG - PCI Express configuration space', 0
s_ecam      db '    ', 0
s_segment   db ', segment ', 0
s_buses     db ', buses ', 0
s_hpet      db '  HPET - high precision event timer at ', 0
s_dsdt_note db '  (The DSDT holds the device tree as AML bytecode; it is listed, not decoded.)', 0

s_t_smbios  db 'System (SMBIOS)', 0
s_no_smbios db '  No SMBIOS table found.', 0
s_bad_smbios db '  The SMBIOS table looks damaged.', 0
s_smb_version db '  SMBIOS ', 0
s_smb_at    db ', table at ', 0
s_l_computer db '  Computer     ', 0
s_l_family  db '  Family       ', 0
s_l_serial  db '  Serial       ', 0
s_l_board   db '  Motherboard  ', 0
s_l_chassis db '  Case         ', 0
s_l_bios    db '  BIOS         ', 0
s_l_cpu     db '  Processor    ', 0
s_l_memory  db '  Memory       ', 0
s_l_slot    db '    ', 0
s_space     db ' ', 0
s_version_sep db ', version ', 0
s_sku       db ', SKU ', 0
s_type      db 'type ', 0
s_by        db ', made by ', 0
s_dated     db ', dated ', 0
s_bios_rel  db ' (release ', 0
s_colon     db ': ', 0
s_empty_socket db 'empty socket', 0
s_cores     db ' cores', 0
s_slash     db ' / ', 0
s_threads2  db ' threads', 0
s_mhz_max   db ' MHz max', 0
s_up_to     db 'up to ', 0
s_in        db ' in ', 0
s_slots     db ' slots', 0
s_slot1     db ' slot', 0
s_unknown_max db 'maximum unknown', 0
s_slot      db 'Slot ', 0
s_paren_open db ' (', 0
s_unknown_size db 'unknown size', 0
s_mts       db ' MT/s', 0
s_running   db ' (running at ', 0
s_empty     db 'empty', 0
s_installed db '    Installed: ', 0
s_of        db ' of ', 0
s_slots_used db ' slots used', 0
s_gb        db ' GB', 0
s_mb        db ' MB', 0
smb_order   db 1, 2, 3, 0, 4, 16, 17, 0xFF
chassis_names:                  ; SMBIOS chassis types
    db 1, 'Other', 0, 2, 'Unknown', 0, 3, 'Desktop', 0
    db 4, 'Low-profile desktop', 0, 5, 'Pizza box', 0, 6, 'Mini tower', 0
    db 7, 'Tower', 0, 8, 'Portable', 0, 9, 'Laptop', 0, 10, 'Notebook', 0
    db 11, 'Handheld', 0, 12, 'Docking station', 0, 13, 'All-in-one', 0
    db 14, 'Sub-notebook', 0, 15, 'Space-saving', 0, 16, 'Lunch box', 0
    db 17, 'Server', 0, 23, 'Rack mount', 0, 24, 'Sealed-case PC', 0
    db 30, 'Tablet', 0, 31, 'Convertible', 0, 32, 'Detachable', 0
    db 33, 'IoT gateway', 0, 34, 'Embedded PC', 0, 35, 'Mini PC', 0
    db 36, 'Stick PC', 0, 0xFF
memtype_names:                  ; SMBIOS memory types
    db 0x07, 'RAM', 0, 0x0F, 'SDRAM', 0, 0x12, 'DDR', 0, 0x13, 'DDR2', 0
    db 0x18, 'DDR3', 0, 0x1A, 'DDR4', 0, 0x1B, 'LPDDR', 0, 0x1C, 'LPDDR2', 0
    db 0x1D, 'LPDDR3', 0, 0x1E, 'LPDDR4', 0, 0x20, 'HBM', 0, 0x21, 'HBM2', 0
    db 0x22, 'DDR5', 0, 0x23, 'LPDDR5', 0, 0x24, 'HBM3', 0, 0xFF
form_names:                     ; SMBIOS memory form factors
    db 0x09, 'DIMM', 0, 0x0B, 'soldered', 0, 0x0D, 'SO-DIMM', 0
    db 0x0F, 'FB-DIMM', 0, 0x10, 'die', 0, 0xFF
smbios3_guid:                   ; F2FD1544-9794-4A2C-992E-E5BBCF20E394
    dd 0xF2FD1544
    dw 0x9794, 0x4A2C
    db 0x99, 0x2E, 0xE5, 0xBB, 0xCF, 0x20, 0xE3, 0x94
smbios_guid:                    ; EB9D2D31-2D88-11D3-9A16-0090273FC14D
    dd 0xEB9D2D31
    dw 0x2D88, 0x11D3
    db 0x9A, 0x16, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D

acpi20_guid:                    ; 8868E871-E4F1-11D3-BC22-0080C73C8881
    dd 0x8868E871
    dw 0xE4F1, 0x11D3
    db 0xBC, 0x22, 0x00, 0x80, 0xC7, 0x3C, 0x88, 0x81
acpi10_guid:                    ; EB9D2D30-2D88-11D3-9A16-0090273FC14D
    dd 0xEB9D2D30
    dw 0x2D88, 0x11D3
    db 0x9A, 0x16, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D

align 8
smb_base    dq 0
smb_end     dq 0
mem_total   dq 0
mem_used    dd 0
mem_slots   dd 0
smb_major   db 0
smb_minor   db 0
smb_type    db 0
align 8
args        dq 0
ids         dq 0
class_sec   dq 0
dev_line    dq 0
cols        dd 80
page_rows   dd 20
lines       dd 0
lpos        dd 0
line_color  dd 0xD8DEE9
dev_count   dd 0
tbl_count   dd 0
cur         dd 0
classreg    dd 0
vid         dw 0
did         dw 0
hdr         db 0
want        db 0
sep         db 0
vendor      times 16 db 0
brand       times 52 db 0
line        times LINE_MAX + 4 db 0
