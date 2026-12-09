; =============================================================================
;  hwinfo_show.inc - hwinfo's readable sections: CPU, system details (SMBIOS),
;  PCI devices with names from pci.ids, and ACPI tables. Included by hwinfo.asm;
;  every label starts with hi_. Lines go through hi_emit to the screen and the
;  report (see hwinfo.asm).
; =============================================================================
hi_LINE_MAX equ 400

; ZF=1 if the argument at RSI is the word at RDI
hi_arg_is:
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

hi_out_c:                          ; AL
    push rdx
    cmp al, 32
    jb .q
    cmp al, 126
    jbe .ok
.q:
    mov al, '?'
.ok:
    mov edx, [hi_lpos]
    cmp edx, hi_LINE_MAX
    jae .full
    push rbx
    lea rbx, [hi_line]
    mov [rbx + rdx], al
    pop rbx
    inc dword [hi_lpos]
.full:
    pop rdx
    ret

hi_out_s:                          ; RSI = zero-terminated string
    push rax
    push rsi
.l:
    lodsb
    test al, al
    jz .done
    call hi_out_c
    jmp .l
.done:
    pop rsi
    pop rax
    ret

hi_out_name:                       ; RSI = text ending at a newline or zero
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
    call hi_out_c
    jmp .l
.done:
    pop rsi
    pop rax
    ret

hi_out_hex:                        ; RAX = value, ECX = digits (no prefix)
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
    lea rbx, [hi_hexd]
    mov al, [rbx + rax]
    call hi_out_c
    loop .l
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

hi_out_addr:                       ; RAX -> "0x" + at least 8 hex digits
    push rcx
    push rax
    mov al, '0'
    call hi_out_c
    mov al, 'x'
    call hi_out_c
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
    call hi_out_hex
    pop rcx
    ret

hi_out_hex0x:                      ; RAX, ECX digits -> "0x...."
    push rax
    mov al, '0'
    call hi_out_c
    mov al, 'x'
    call hi_out_c
    pop rax
    jmp hi_out_hex

hi_out_dec:                        ; RAX = unsigned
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
    call hi_out_c
    loop .out
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

hi_out_chars:                      ; RSI = text, ECX = count (trailing spaces dropped)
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
    call hi_out_c
    loop .l
    pop rsi
.done:
    pop rcx
    pop rax
    ret

; Print the line (in colour line_color) and keep count for paging
hi_emit:                        ; the line -> hwpoll-style output (screen + report)
    push rax
    push rcx
    push rsi
    push rdi
    lea rsi, [hi_line]
    lea rdi, [line]
    mov ecx, [hi_lpos]
    mov [lpos], ecx
    rep movsb
    mov eax, [hi_line_color]
    mov [line_color], eax
    mov dword [hi_line_color], 0xD8DEE9
    mov dword [hi_lpos], 0
    pop rdi
    pop rsi
    pop rcx
    pop rax
    jmp emits

hi_title:                          ; RSI = section title
    mov dword [hi_line_color], 0xFFD166
    call hi_out_s
    jmp hi_emit

; =============================================================================
;  CPU
; =============================================================================
hi_cpu_section:
    lea rsi, [hi_s_t_cpu]
    call hi_title
    mov eax, 0x80000000         ; brand string (leaves 0x80000002-4)
    cpuid
    cmp eax, 0x80000004
    jb .no_brand
    lea rdi, [hi_brand]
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
    lea rsi, [hi_s_indent]
    call hi_out_s
    lea rsi, [hi_brand]
.skip:
    cmp byte [rsi], ' '
    jne .print
    inc rsi
    jmp .skip
.print:
    call hi_out_s
    call hi_emit
.no_brand:
    xor eax, eax                ; vendor
    cpuid
    mov [hi_vendor], ebx
    mov [hi_vendor + 4], edx
    mov [hi_vendor + 8], ecx
    lea rsi, [hi_s_cpu_vendor]
    call hi_out_s
    lea rsi, [hi_vendor]
    call hi_out_s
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
    lea rsi, [hi_s_family]
    call hi_out_s
    mov eax, r12d
    call hi_out_dec
    lea rsi, [hi_s_model]
    call hi_out_s
    mov eax, r13d
    call hi_out_dec
    lea rsi, [hi_s_stepping]
    call hi_out_s
    mov eax, r8d
    and eax, 15
    call hi_out_dec
    call hi_emit
    bt r11d, 28                 ; logical processors per package
    jnc .no_count
    lea rsi, [hi_s_threads]
    call hi_out_s
    mov eax, r9d
    shr eax, 16
    and eax, 0xFF
    call hi_out_dec
    call hi_emit
.no_count:
    lea rsi, [hi_s_features]       ; a few well-known features
    call hi_out_s
    lea rbx, [hi_feat1]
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
    call hi_out_s
    mov al, ' '
    call hi_out_c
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
    lea rsi, [hi_s_avx2]
    call hi_out_s
.no_avx2:
    bt ebx, 16
    jnc .feat_end
    lea rsi, [hi_s_avx512]
    call hi_out_s
.feat_end:
    call hi_emit
    bt r10d, 31                 ; hypervisor present
    jnc .done
    lea rsi, [hi_s_vm]
    call hi_out_s
    call hi_emit
.done:
    jmp hi_emit                    ; blank line

; =============================================================================
;  PCI
; =============================================================================

; EAX = bus << 16 | device << 11 | function << 8 | offset -> EAX = dword
hi_cfg_read:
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

hi_pci_section:
    lea rsi, [hi_s_t_pci]
    call hi_title
    lea rdi, [hi_s_ids_name]       ; pci.ids: current folder, root, /programs
    api LOAD_FILE
    test rax, rax
    jnz .ids
    lea rdi, [hi_s_ids_root]
    api LOAD_FILE
    test rax, rax
    jnz .ids
    lea rdi, [hi_s_ids_progs]
    api LOAD_FILE
    test rax, rax
    jnz .ids
    lea rsi, [hi_s_no_ids]
    call hi_out_s
    call hi_emit
    jmp .scan
.ids:
    mov [hi_ids], rax
    call hi_find_class_section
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
    call hi_cfg_read
    cmp ax, 0xFFFF
    je .next_dev
    mov eax, r14d               ; multi-function device?
    or eax, 0x0C
    call hi_cfg_read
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
    mov [hi_cur], eax
    call hi_cfg_read
    cmp ax, 0xFFFF
    je .skip_fn
    call hi_show_device
    inc dword [hi_dev_count]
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
    mov eax, [hi_dev_count]
    call hi_out_dec
    lea rsi, [hi_s_devices]
    call hi_out_s
    call hi_emit
    jmp hi_emit

; Read config register EDX of the current function
hi_cur_read:
    mov eax, [hi_cur]
    or eax, edx
    jmp hi_cfg_read

hi_show_device:
    xor edx, edx
    call hi_cur_read
    mov [hi_vid], ax
    shr eax, 16
    mov [hi_did], ax
    mov edx, 0x08
    call hi_cur_read
    mov [hi_classreg], eax
    mov edx, 0x0C
    call hi_cur_read
    shr eax, 16
    and eax, 0x7F
    mov [hi_hdr], al

    ; line 1: address, class
    mov dword [hi_line_color], 0x7FDBFF
    mov eax, [hi_cur]
    shr eax, 16
    and eax, 0xFF
    mov ecx, 2
    call hi_out_hex
    mov al, ':'
    call hi_out_c
    mov eax, [hi_cur]
    shr eax, 11
    and eax, 31
    mov ecx, 2
    call hi_out_hex
    mov al, '.'
    call hi_out_c
    mov eax, [hi_cur]
    shr eax, 8
    and eax, 7
    mov ecx, 1
    call hi_out_hex
    lea rsi, [hi_s_two]
    call hi_out_s
    call hi_out_class
    lea rsi, [hi_s_open]
    call hi_out_s
    mov eax, [hi_classreg]
    shr eax, 16
    mov ecx, 4
    call hi_out_hex
    mov al, ']'
    call hi_out_c
    call hi_emit

    ; line 2: vendor, device, IDs
    lea rsi, [hi_s_indent9]
    call hi_out_s
    movzx eax, word [hi_vid]
    call hi_find_vendor
    jc .no_vendor
    mov rbx, rsi                ; vendor line
    add rsi, 4
    call hi_skip_sp
    call hi_out_name
    mov al, ' '
    call hi_out_c
    mov rsi, rbx
    movzx eax, word [hi_did]
    call hi_find_device
    jc .no_device
    mov [hi_dev_line], rsi
    add rsi, 5
    call hi_skip_sp
    call hi_out_name
    jmp .ids
.no_vendor:
    lea rsi, [hi_s_unknown_vendor]
    call hi_out_s
.no_device:
    mov qword [hi_dev_line], 0
    lea rsi, [hi_s_unknown_device]
    call hi_out_s
.ids:
    lea rsi, [hi_s_open]
    call hi_out_s
    movzx eax, word [hi_vid]
    mov ecx, 4
    call hi_out_hex
    mov al, ':'
    call hi_out_c
    movzx eax, word [hi_did]
    call hi_out_hex
    lea rsi, [hi_s_rev]
    call hi_out_s
    movzx eax, byte [hi_classreg]
    mov ecx, 2
    call hi_out_hex
    mov al, ')'
    call hi_out_c
    call hi_emit

    ; line 3: subsystem (ordinary devices only)
    cmp byte [hi_hdr], 0
    jne .resources
    mov edx, 0x2C
    call hi_cur_read
    mov r8d, eax
    cmp ax, 0
    je .resources
    cmp ax, 0xFFFF
    je .resources
    lea rsi, [hi_s_subsys]
    call hi_out_s
    mov rsi, [hi_dev_line]
    test rsi, rsi
    jz .sub_vendor
    movzx eax, r8w
    mov edx, r8d
    shr edx, 16
    call hi_find_subsys
    jc .sub_vendor
    add rsi, 11
    call hi_skip_sp
    call hi_out_name
    jmp .sub_ids
.sub_vendor:                    ; at least name the subsystem's vendor
    movzx eax, r8w
    call hi_find_vendor
    jc .sub_ids
    add rsi, 4
    call hi_skip_sp
    call hi_out_name
.sub_ids:
    lea rsi, [hi_s_open]
    call hi_out_s
    movzx eax, r8w
    mov ecx, 4
    call hi_out_hex
    mov al, ':'
    call hi_out_c
    mov eax, r8d
    shr eax, 16
    call hi_out_hex
    mov al, ']'
    call hi_out_c
    call hi_emit

.resources:                     ; line 4: memory, I/O ports, IRQ, bridges
    lea rsi, [hi_s_indent9]
    call hi_out_s
    mov byte [hi_sep], 0
    mov ebx, 6                  ; BARs: 6 for devices, 2 for bridges
    cmp byte [hi_hdr], 0
    je .bars
    mov ebx, 2
    cmp byte [hi_hdr], 1
    je .bars
    xor ebx, ebx
.bars:
    xor r9d, r9d
.bar:
    cmp r9d, ebx
    jae .bars_done
    lea edx, [r9d * 4 + 0x10]
    call hi_cur_read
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
    call hi_cur_read
    shl rax, 32
    or rcx, rax
    inc r9d
.mem32:
    test rcx, rcx
    jz .bar
    call hi_separator
    lea rsi, [hi_s_mem]
    call hi_out_s
    mov rax, rcx
    call hi_out_addr
    mov eax, r11d               ; " (64-bit, prefetchable)" as applicable
    shr eax, 1
    and eax, 3
    cmp eax, 2
    jne .not64
    lea rsi, [hi_s_64]
    call hi_out_s
    test r11d, 8
    jz .close
    lea rsi, [hi_s_prefetch2]
    call hi_out_s
    jmp .close
.not64:
    test r11d, 8
    jz .bar
    lea rsi, [hi_s_prefetch]
    call hi_out_s
.close:
    mov al, ')'
    call hi_out_c
    jmp .bar
.io:
    and eax, 0xFFFC
    jz .bar
    call hi_separator
    lea rsi, [hi_s_io]
    call hi_out_s
    mov ecx, 4
    call hi_out_hex0x
    jmp .bar
.bars_done:
    mov edx, 0x3C               ; interrupt line / pin
    call hi_cur_read
    test ah, ah
    jz .no_irq
    cmp al, 0xFF
    je .no_irq
    cmp al, 0
    je .no_irq
    call hi_separator
    lea rsi, [hi_s_irq]
    call hi_out_s
    movzx eax, al
    call hi_out_dec
.no_irq:
    cmp byte [hi_hdr], 1           ; PCI-to-PCI bridge: which buses are behind it
    jne .no_bridge
    mov edx, 0x18
    call hi_cur_read
    mov r8d, eax
    call hi_separator
    lea rsi, [hi_s_bridge]
    call hi_out_s
    mov eax, r8d
    shr eax, 8
    and eax, 0xFF
    mov ecx, 2
    call hi_out_hex
    mov al, '-'
    call hi_out_c
    mov eax, r8d
    shr eax, 16
    and eax, 0xFF
    call hi_out_hex
.no_bridge:
    cmp byte [hi_sep], 0
    jne .emit4
    lea rsi, [hi_s_no_res]
    call hi_out_s
.emit4:
    jmp hi_emit

hi_separator:
    cmp byte [hi_sep], 0
    je .first
    push rsi
    lea rsi, [hi_s_comma]
    call hi_out_s
    pop rsi
.first:
    mov byte [hi_sep], 1
    ret

; Class name: subclass name if known, else class name, else "Class xx"
hi_out_class:
    push rax
    push rsi
    mov eax, [hi_classreg]
    shr eax, 24
    call hi_find_class
    jc .unknown
    mov rbx, rsi
    mov eax, [hi_classreg]
    shr eax, 16
    and eax, 0xFF
    call hi_find_subclass
    jc .class_only
    add rsi, 3
    call hi_skip_sp
    call hi_out_name
    jmp .done
.class_only:
    lea rsi, [rbx + 4]
    call hi_skip_sp
    call hi_out_name
    jmp .done
.unknown:
    lea rsi, [hi_s_class]
    call hi_out_s
    mov eax, [hi_classreg]
    shr eax, 24
    mov ecx, 2
    call hi_out_hex
.done:
    pop rsi
    pop rax
    ret

; =============================================================================
;  pci.ids lookups (the file is plain text, one entry per line)
; =============================================================================

hi_next_line:                      ; RSI -> start of the following line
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

hi_skip_sp:
    cmp byte [rsi], ' '
    je .s
    cmp byte [rsi], 9
    jne .r
.s:
    inc rsi
    jmp hi_skip_sp
.r:
    ret

; RSI -> EDX = value of ECX hex digits. CF if not hex.
hi_parse_hex:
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
hi_find_vendor:
    push rcx
    push rdx
    mov rsi, [hi_ids]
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
    call hi_parse_hex
    pop rcx
    jc .next
    cmp byte [rsi + 4], ' '
    jne .next
    cmp edx, eax
    je .found
    ja .nf
.next:
    call hi_next_line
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
hi_find_device:
    push rcx
    push rdx
.l:
    call hi_next_line
    mov cl, [rsi]
    cmp cl, '#'
    je .l
    cmp cl, 9
    jne .nf                     ; next vendor: not listed
    cmp byte [rsi + 1], 9
    je .l                       ; a subsystem line
    inc rsi
    mov ecx, 4
    call hi_parse_hex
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
hi_find_subsys:
    push rbx
    push rcx
    push r8
    mov r8d, edx
.l:
    call hi_next_line
    mov cl, [rsi]
    cmp cl, '#'
    je .l
    cmp cl, 9
    jne .nf
    cmp byte [rsi + 1], 9
    jne .nf                     ; next device
    add rsi, 2
    mov ecx, 4
    call hi_parse_hex
    mov ebx, edx
    lea rsi, [rsi + 5]
    call hi_parse_hex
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

hi_find_class_section:             ; remember where the "C xx" lines begin
    push rsi
    mov rsi, [hi_ids]
.l:
    cmp byte [rsi], 0
    je .done
    cmp byte [rsi], 'C'
    jne .next
    cmp byte [rsi + 1], ' '
    jne .next
    mov [hi_class_sec], rsi
    jmp .done
.next:
    call hi_next_line
    jmp .l
.done:
    pop rsi
    ret

; EAX = class code -> RSI = "C xx" line. CF if not found.
hi_find_class:
    push rcx
    push rdx
    mov rsi, [hi_class_sec]
    test rsi, rsi
    jz .nf
.l:
    cmp byte [rsi], 0
    je .nf
    cmp byte [rsi], 'C'
    jne .next
    add rsi, 2
    mov ecx, 2
    call hi_parse_hex
    lea rsi, [rsi - 2]
    jc .next
    cmp edx, eax
    je .found
.next:
    call hi_next_line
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
hi_find_subclass:
    push rcx
    push rdx
.l:
    call hi_next_line
    mov cl, [rsi]
    cmp cl, '#'
    je .l
    cmp cl, 9
    jne .nf
    cmp byte [rsi + 1], 9
    je .l                       ; a programming-interface line
    inc rsi
    mov ecx, 2
    call hi_parse_hex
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
hi_acpi_section:
    lea rsi, [hi_s_t_acpi]
    call hi_title
    api SYSTEM_TABLE            ; find the RSDP in the UEFI configuration table
    mov rcx, [rax + 104]        ; number of entries
    mov rbx, [rax + 112]        ; entries: GUID (16 bytes) + pointer
    lea rsi, [hi_acpi20_guid]
    call hi_find_config
    jnc .rsdp
    lea rsi, [hi_acpi10_guid]
    call hi_find_config
    jnc .rsdp
    lea rsi, [hi_s_no_acpi]
    call hi_out_s
    jmp hi_emit
.rsdp:
    mov r12, rax                ; RSDP
    mov rdx, 'RSD PTR '
    cmp [r12], rdx
    jne .bad
    lea rsi, [hi_s_rsdp]
    call hi_out_s
    mov rax, r12
    call hi_out_addr
    lea rsi, [hi_s_revision]
    call hi_out_s
    movzx eax, byte [r12 + 15]
    call hi_out_dec
    lea rsi, [hi_s_oem]
    call hi_out_s
    lea rsi, [r12 + 9]
    mov ecx, 6
    call hi_out_chars
    call hi_emit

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
    mov [hi_tbl_count], eax
    lea rsi, [hi_s_tables]
    call hi_out_s
    mov rax, r14
    call hi_out_addr
    lea rsi, [hi_s_tables2]
    call hi_out_s
    mov eax, [hi_tbl_count]
    call hi_out_dec
    lea rsi, [hi_s_tables3]
    call hi_out_s
    call hi_emit
    lea rsi, [hi_s_tbl_head]
    call hi_out_s
    call hi_emit

    xor ebx, ebx                ; list every table
.list:
    cmp ebx, [hi_tbl_count]
    jae .listed
    call hi_table_ptr
    test rax, rax
    jz .list_next
    call hi_table_line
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
    call hi_table_line
.list_next:
    inc ebx
    jmp .list
.listed:
    call hi_emit

    xor ebx, ebx                ; decode the useful ones
.decode:
    cmp ebx, [hi_tbl_count]
    jae .done
    call hi_table_ptr
    test rax, rax
    jz .decode_next
    mov rdx, rax
    mov eax, [rdx]
    cmp eax, 'FACP'
    jne .not_fadt
    call hi_show_fadt
.not_fadt:
    cmp eax, 'APIC'
    jne .not_madt
    call hi_show_madt
.not_madt:
    cmp eax, 'MCFG'
    jne .not_mcfg
    call hi_show_mcfg
.not_mcfg:
    cmp eax, 'HPET'
    jne .decode_next
    call hi_show_hpet
.decode_next:
    inc ebx
    jmp .decode
.done:
    lea rsi, [hi_s_dsdt_note]
    call hi_out_s
    jmp hi_emit
.bad:
    lea rsi, [hi_s_bad_acpi]
    call hi_out_s
    jmp hi_emit

; RBX = entry number -> RAX = table address (R14 = root table, R13D = size)
hi_table_ptr:
    lea rax, [r14 + 36]
    cmp r13d, 8
    je .x
    mov eax, [rax + rbx * 4]
    ret
.x:
    mov rax, [rax + rbx * 8]
    ret

; RAX = table -> "  SIGN  address  length  OEM table ID"
hi_table_line:
    push rax
    push rcx
    push rsi
    mov rcx, rax
    lea rsi, [hi_s_indent]
    call hi_out_s
    mov rsi, rcx
    mov ecx, 4
    call hi_out_chars_raw
    lea rsi, [hi_s_two]
    call hi_out_s
    mov rax, rsi
    mov rax, [rsp + 16]
    call hi_out_addr
    lea rsi, [hi_s_two]
    call hi_out_s
    mov rax, [rsp + 16]
    mov eax, [rax + 4]
    call hi_out_dec
    lea rsi, [hi_s_bytes]
    call hi_out_s
    mov rsi, [rsp + 16]
    add rsi, 10                 ; OEM ID (6) + OEM table ID (8)
    mov ecx, 6
    call hi_out_chars
    mov al, ' '
    call hi_out_c
    add rsi, 6
    mov ecx, 8
    call hi_out_chars
    call hi_emit
    pop rsi
    pop rcx
    pop rax
    ret

hi_out_chars_raw:                  ; RSI, ECX: exactly ECX characters
    push rax
    push rcx
    push rsi
.l:
    lodsb
    call hi_out_c
    loop .l
    pop rsi
    pop rcx
    pop rax
    ret

; RSI = GUID, RBX = configuration table, RCX = entries -> RAX = pointer
hi_find_config:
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
hi_port_item:
    test eax, eax
    jz .ret
    call hi_separator
    call hi_out_s
    mov ecx, 4
    push rax
    call hi_out_hex0x
    pop rax
.ret:
    ret

hi_show_fadt:                      ; RDX = FADT
    push rax
    lea rsi, [hi_s_fadt]
    mov dword [hi_line_color], 0x7FDBFF
    call hi_out_s
    call hi_emit
    lea rsi, [hi_s_indent4]
    call hi_out_s
    mov byte [hi_sep], 0
    call hi_separator
    lea rsi, [hi_s_sci]
    call hi_out_s
    movzx eax, word [rdx + 46]
    call hi_out_dec
    mov eax, [rdx + 48]
    lea rsi, [hi_s_smi]
    call hi_port_item
    mov eax, [rdx + 56]
    lea rsi, [hi_s_pm1a_evt]
    call hi_port_item
    mov eax, [rdx + 64]
    lea rsi, [hi_s_pm1a_cnt]
    call hi_port_item
    mov eax, [rdx + 76]
    lea rsi, [hi_s_pm_tmr]
    call hi_port_item
    call hi_emit
    cmp dword [rdx + 4], 129    ; reset register (ACPI 2.0+)
    jb .no_reset
    mov rax, [rdx + 120]
    test rax, rax
    jz .no_reset
    lea rsi, [hi_s_reset]
    call hi_out_s
    cmp byte [rdx + 116], 1     ; 1 = I/O space, otherwise memory
    jne .reset_mem
    lea rsi, [hi_s_io_port]
    call hi_out_s
    mov rax, [rdx + 120]
    mov ecx, 4
    call hi_out_hex0x
    jmp .reset_value
.reset_mem:
    lea rsi, [hi_s_memory_at]
    call hi_out_s
    mov rax, [rdx + 120]
    call hi_out_addr
.reset_value:
    lea rsi, [hi_s_value]
    call hi_out_s
    movzx eax, byte [rdx + 128]
    mov ecx, 2
    call hi_out_hex0x
    call hi_emit
.no_reset:
    bt dword [rdx + 112], 20    ; hardware-reduced ACPI
    jnc .done
    lea rsi, [hi_s_hw_reduced]
    call hi_out_s
    call hi_emit
.done:
    pop rax
    ret

hi_show_madt:                      ; RDX = MADT
    push rax
    push rbx
    push r8
    push r9
    push r10
    lea rsi, [hi_s_madt]
    mov dword [hi_line_color], 0x7FDBFF
    call hi_out_s
    call hi_emit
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
    lea rsi, [hi_s_indent4]
    call hi_out_s
    mov eax, r9d
    call hi_out_dec
    lea rsi, [hi_s_cpus]
    call hi_out_s
    mov eax, r10d
    call hi_out_addr
    call hi_emit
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
    lea rsi, [hi_s_ioapic]
    call hi_out_s
    movzx eax, byte [rdx + r8 + 2]
    call hi_out_dec
    lea rsi, [hi_s_at]
    call hi_out_s
    mov eax, [rdx + r8 + 4]
    call hi_out_addr
    lea rsi, [hi_s_gsi_base]
    call hi_out_s
    mov eax, [rdx + r8 + 8]
    call hi_out_dec
    call hi_emit
    jmp .next
.not_ioapic:
    cmp eax, 2
    jne .next
    lea rsi, [hi_s_override]
    call hi_out_s
    movzx eax, byte [rdx + r8 + 3]
    call hi_out_dec
    lea rsi, [hi_s_to_gsi]
    call hi_out_s
    mov eax, [rdx + r8 + 4]
    call hi_out_dec
    movzx eax, word [rdx + r8 + 8] ; polarity / trigger
    test eax, eax
    jz .ov_done
    mov ebx, eax
    and ebx, 3
    lea rsi, [hi_s_active_high]
    cmp ebx, 1
    je .pol
    lea rsi, [hi_s_active_low]
    cmp ebx, 3
    jne .trig
.pol:
    call hi_out_s
.trig:
    shr eax, 2
    and eax, 3
    lea rsi, [hi_s_edge]
    cmp eax, 1
    je .tr
    lea rsi, [hi_s_level]
    cmp eax, 3
    jne .ov_done
.tr:
    call hi_out_s
.ov_done:
    call hi_emit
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

hi_show_mcfg:                      ; RDX = MCFG
    push rax
    push r8
    lea rsi, [hi_s_mcfg]
    mov dword [hi_line_color], 0x7FDBFF
    call hi_out_s
    call hi_emit
    mov r8d, 44
.l:
    lea eax, [r8d + 16]
    cmp eax, [rdx + 4]
    ja .done
    lea rsi, [hi_s_ecam]
    call hi_out_s
    mov rax, [rdx + r8]
    call hi_out_addr
    lea rsi, [hi_s_segment]
    call hi_out_s
    movzx eax, word [rdx + r8 + 8]
    call hi_out_dec
    lea rsi, [hi_s_buses]
    call hi_out_s
    movzx eax, byte [rdx + r8 + 10]
    call hi_out_dec
    mov al, '-'
    call hi_out_c
    movzx eax, byte [rdx + r8 + 11]
    call hi_out_dec
    call hi_emit
    add r8d, 16
    jmp .l
.done:
    pop r8
    pop rax
    ret

hi_show_hpet:                      ; RDX = HPET
    push rax
    lea rsi, [hi_s_hpet]
    mov dword [hi_line_color], 0x7FDBFF
    call hi_out_s
    mov rax, [rdx + 44]
    call hi_out_addr
    call hi_emit
    pop rax
    ret

; =============================================================================
;  SMBIOS: computer, motherboard, BIOS, processors and memory modules
;
;  The firmware publishes a table of structures. Each has a type, a length
;  and a handle, followed by its text strings (each zero-terminated, the
;  list ended by an extra zero); fields refer to strings by number.
; =============================================================================
hi_smbios_section:
    lea rsi, [hi_s_t_smbios]
    call hi_title
    api SYSTEM_TABLE
    mov rcx, [rax + 104]
    mov rbx, [rax + 112]
    lea rsi, [hi_smbios3_guid]     ; prefer the 64-bit SMBIOS 3 entry point
    call hi_find_config
    jnc .v3
    lea rsi, [hi_smbios_guid]
    call hi_find_config
    jnc .v2
    lea rsi, [hi_s_no_smbios]
    call hi_out_s
    call hi_emit
    jmp hi_emit
.v3:
    cmp dword [rax], '_SM3'
    jne .bad
    movzx ecx, byte [rax + 7]
    mov [hi_smb_major], cl
    movzx ecx, byte [rax + 8]
    mov [hi_smb_minor], cl
    mov rdx, [rax + 16]         ; table address
    mov ecx, [rax + 12]         ; maximum table size
    jmp .have
.v2:
    cmp dword [rax], '_SM_'
    jne .bad
    movzx ecx, byte [rax + 6]
    mov [hi_smb_major], cl
    movzx ecx, byte [rax + 7]
    mov [hi_smb_minor], cl
    mov edx, [rax + 24]
    movzx ecx, word [rax + 22]
.have:
    test rdx, rdx
    jz .bad
    mov [hi_smb_base], rdx
    add rcx, rdx
    mov [hi_smb_end], rcx
    lea rsi, [hi_s_smb_version]
    call hi_out_s
    movzx eax, byte [hi_smb_major]
    call hi_out_dec
    mov al, '.'
    call hi_out_c
    movzx eax, byte [hi_smb_minor]
    call hi_out_dec
    lea rsi, [hi_s_smb_at]
    call hi_out_s
    mov rax, [hi_smb_base]
    call hi_out_addr
    call hi_emit
    lea rsi, [hi_smb_order]        ; one pass over the table per type, in order
.pass:
    movzx eax, byte [rsi]
    cmp eax, 0xFF
    je .passes_done
    call hi_smb_pass
    inc rsi
    jmp .pass
.passes_done:
    jmp hi_emit
.bad:
    lea rsi, [hi_s_bad_smbios]
    call hi_out_s
    call hi_emit
    jmp hi_emit

; EAX = structure type: call its printer for every structure of that type
hi_smb_pass:
    push rax
    push rbx
    push rcx
    push rsi
    mov [hi_smb_type], al
    cmp eax, 17                 ; memory modules: count them as we go
    jne .start
    mov qword [hi_mem_total], 0
    mov dword [hi_mem_used], 0
    mov dword [hi_mem_slots], 0
.start:
    mov rbx, [hi_smb_base]
.l:
    lea rax, [rbx + 4]
    cmp rax, [hi_smb_end]
    ja .done
    movzx ecx, byte [rbx + 1]   ; formatted length
    cmp ecx, 4
    jb .done
    cmp byte [rbx], 127         ; end-of-table structure
    je .done
    mov al, [rbx]
    cmp al, [hi_smb_type]
    jne .next
    push rcx
    call hi_smb_print
    pop rcx
.next:
    lea rsi, [rbx + rcx]        ; skip the strings: up to a double zero
.z:
    cmp rsi, [hi_smb_end]
    jae .done
    cmp word [rsi], 0
    je .found
    inc rsi
    jmp .z
.found:
    lea rbx, [rsi + 2]
    jmp .l
.done:
    cmp byte [hi_smb_type], 17
    jne .ret
    cmp dword [hi_mem_slots], 0
    je .ret
    lea rsi, [hi_s_installed]      ; memory summary after the module list
    call hi_out_s
    mov rax, [hi_mem_total]
    call hi_out_mb
    lea rsi, [hi_s_in]
    call hi_out_s
    mov eax, [hi_mem_used]
    call hi_out_dec
    lea rsi, [hi_s_of]
    call hi_out_s
    mov eax, [hi_mem_slots]
    call hi_out_dec
    lea rsi, [hi_s_slots_used]
    call hi_out_s
    call hi_emit
.ret:
    pop rsi
    pop rcx
    pop rbx
    pop rax
    ret

hi_smb_print:                      ; RBX = structure
    movzx eax, byte [rbx]
    cmp eax, 0
    je hi_smb_bios
    cmp eax, 1
    je hi_smb_system
    cmp eax, 2
    je hi_smb_board
    cmp eax, 3
    je hi_smb_chassis
    cmp eax, 4
    je hi_smb_cpu
    cmp eax, 16
    je hi_smb_memarray
    cmp eax, 17
    je hi_smb_memdev
    ret

; ECX = offset of a string number in structure RBX -> RSI = string, or 0
hi_smb_string:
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
    cmp rsi, [hi_smb_end]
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
hi_smb_field:
    push rsi
    push rcx
    call hi_smb_string
    test rsi, rsi
    jz .none
    xor ecx, ecx
.len:
    cmp byte [rsi + rcx], 0
    je .print
    inc ecx
    jmp .len
.print:
    call hi_out_chars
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
hi_smb_field_sep:
    push rsi
    push rcx
    call hi_smb_string
    test rsi, rsi
    pop rcx
    pop rsi
    jz .none
    call hi_out_s
    jmp hi_smb_field
.none:
    stc
    ret

hi_smb_label:                      ; RSI = "  Label       "
    call hi_out_s
    ret

hi_smb_system:                     ; type 1
    lea rsi, [hi_s_l_computer]
    call hi_smb_label
    mov ecx, 4                  ; manufacturer, product
    call hi_smb_field
    lea rsi, [hi_s_space]
    mov ecx, 5
    call hi_smb_field_sep
    lea rsi, [hi_s_version_sep]
    mov ecx, 6
    call hi_smb_field_sep
    call hi_emit
    mov ecx, 0x1A               ; family (SMBIOS 2.4+)
    call hi_smb_string
    test rsi, rsi
    jz .serial
    lea rsi, [hi_s_l_family]
    call hi_smb_label
    mov ecx, 0x1A
    call hi_smb_field
    lea rsi, [hi_s_sku]
    mov ecx, 0x19
    call hi_smb_field_sep
    call hi_emit
.serial:
    mov ecx, 7
    call hi_smb_string
    test rsi, rsi
    jz .done
    lea rsi, [hi_s_l_serial]
    call hi_smb_label
    mov ecx, 7
    call hi_smb_field
    call hi_emit
.done:
    ret

hi_smb_board:                      ; type 2
    lea rsi, [hi_s_l_board]
    call hi_smb_label
    mov ecx, 4
    call hi_smb_field
    lea rsi, [hi_s_space]
    mov ecx, 5
    call hi_smb_field_sep
    lea rsi, [hi_s_version_sep]
    mov ecx, 6
    call hi_smb_field_sep
    call hi_emit
    ret

hi_smb_chassis:                    ; type 3
    lea rsi, [hi_s_l_chassis]
    call hi_smb_label
    movzx eax, byte [rbx + 5]
    and eax, 0x7F
    lea rsi, [hi_chassis_names]
    call hi_lookup_name
    jnc .named
    lea rsi, [hi_s_type]
    call hi_out_s
    call hi_out_dec
    jmp .maker
.named:
    call hi_out_s
.maker:
    lea rsi, [hi_s_by]
    mov ecx, 4
    call hi_smb_field_sep
    call hi_emit
    ret

hi_smb_bios:                       ; type 0
    lea rsi, [hi_s_l_bios]
    call hi_smb_label
    mov ecx, 4                  ; vendor, version
    call hi_smb_field
    lea rsi, [hi_s_space]
    mov ecx, 5
    call hi_smb_field_sep
    lea rsi, [hi_s_dated]
    mov ecx, 8
    call hi_smb_field_sep
    cmp byte [rbx + 1], 0x16    ; BIOS release major/minor (2.4+)
    jb .done
    cmp byte [rbx + 0x14], 0xFF
    je .done
    lea rsi, [hi_s_bios_rel]
    call hi_out_s
    movzx eax, byte [rbx + 0x14]
    call hi_out_dec
    mov al, '.'
    call hi_out_c
    movzx eax, byte [rbx + 0x15]
    call hi_out_dec
    mov al, ')'
    call hi_out_c
.done:
    call hi_emit
    ret

hi_smb_cpu:                        ; type 4
    lea rsi, [hi_s_l_cpu]
    call hi_smb_label
    mov ecx, 4                  ; socket name
    call hi_smb_field
    jc .no_socket
    lea rsi, [hi_s_colon]
    call hi_out_s
.no_socket:
    test byte [rbx + 0x18], 0x40 ; socket populated?
    jnz .populated
    lea rsi, [hi_s_empty_socket]
    call hi_out_s
    jmp hi_emit
.populated:
    mov ecx, 0x10               ; version: usually the model name
    call hi_smb_field
    jnc .speeds
    mov ecx, 7                  ; else the manufacturer
    call hi_smb_field
.speeds:
    cmp byte [rbx + 1], 0x26    ; cores / threads (2.5+)
    jb .mhz
    movzx eax, byte [rbx + 0x23]
    test eax, eax
    jz .mhz
    lea rsi, [hi_s_comma]
    call hi_out_s
    call hi_out_dec
    lea rsi, [hi_s_cores]
    call hi_out_s
    movzx eax, byte [rbx + 0x25]
    test eax, eax
    jz .mhz
    lea rsi, [hi_s_slash]
    call hi_out_s
    call hi_out_dec
    lea rsi, [hi_s_threads2]
    call hi_out_s
.mhz:
    movzx eax, word [rbx + 0x14] ; maximum speed
    test eax, eax
    jz .done
    lea rsi, [hi_s_comma]
    call hi_out_s
    call hi_out_dec
    lea rsi, [hi_s_mhz_max]
    call hi_out_s
.done:
    jmp hi_emit

hi_smb_memarray:                   ; type 16: the board's memory capacity
    cmp byte [rbx + 5], 3       ; "use" = system memory (not cache, flash...)
    jne .done
    lea rsi, [hi_s_l_memory]
    call hi_smb_label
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
    lea rsi, [hi_s_up_to]
    call hi_out_s
    call hi_out_mb
    lea rsi, [hi_s_in]
    call hi_out_s
    movzx eax, word [rbx + 0x0D]
    call hi_out_dec
    lea rsi, [hi_s_slots]
    cmp eax, 1
    jne .plural
    lea rsi, [hi_s_slot1]
.plural:
    call hi_out_s
    jmp hi_emit
.unknown:
    lea rsi, [hi_s_unknown_max]
    call hi_out_s
    jmp hi_emit
.done:
    ret

hi_smb_memdev:                     ; type 17: one memory slot
    inc dword [hi_mem_slots]
    lea rsi, [hi_s_l_slot]
    call hi_out_s
    mov ecx, 0x10               ; device locator ("DIMM A")
    call hi_smb_field
    jnc .bank
    lea rsi, [hi_s_slot]
    call hi_out_s
    mov eax, [hi_mem_slots]
    call hi_out_dec
.bank:
    lea rsi, [hi_s_paren_open]     ; bank locator ("BANK 0")
    mov ecx, 0x11
    call hi_smb_field_sep
    jc .colon
    mov al, ')'
    call hi_out_c
.colon:
    lea rsi, [hi_s_colon]
    call hi_out_s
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
    add [hi_mem_total], rax
    inc dword [hi_mem_used]
    call hi_out_mb
    jmp .type
.unknown_size:
    lea rsi, [hi_s_unknown_size]
    call hi_out_s
.type:
    movzx eax, byte [rbx + 0x12] ; memory type
    lea rsi, [hi_memtype_names]
    call hi_lookup_name
    jc .form
    mov al, ' '
    call hi_out_c
    call hi_out_s
.form:
    movzx eax, byte [rbx + 0x0E] ; form factor
    lea rsi, [hi_form_names]
    call hi_lookup_name
    jc .speed
    mov al, ' '
    call hi_out_c
    call hi_out_s
.speed:
    cmp byte [rbx + 1], 0x17
    jb .maker
    movzx eax, word [rbx + 0x15]
    test eax, eax
    jz .maker
    lea rsi, [hi_s_comma]
    call hi_out_s
    call hi_out_dec
    lea rsi, [hi_s_mts]
    call hi_out_s
    cmp byte [rbx + 1], 0x22    ; configured (actual) speed, if different
    jb .maker
    movzx ecx, word [rbx + 0x20]
    test ecx, ecx
    jz .maker
    cmp ecx, eax
    je .maker
    lea rsi, [hi_s_running]
    call hi_out_s
    mov eax, ecx
    call hi_out_dec
    mov al, ')'
    call hi_out_c
.maker:
    lea rsi, [hi_s_comma]
    mov ecx, 0x17               ; manufacturer, part number
    call hi_smb_field_sep
    lea rsi, [hi_s_space]
    mov ecx, 0x1A
    call hi_smb_field_sep
    jmp hi_emit
.empty:
    lea rsi, [hi_s_empty]
    call hi_out_s
    jmp hi_emit

; RAX = megabytes -> "N GB" when a whole number of GB, else "N MB"
hi_out_mb:
    push rax
    push rdx
    push rsi
    test rax, rax
    jz .mb
    test eax, 1023
    jnz .mb
    shr rax, 10
    call hi_out_dec
    lea rsi, [hi_s_gb]
    jmp .unit
.mb:
    call hi_out_dec
    lea rsi, [hi_s_mb]
.unit:
    call hi_out_s
    pop rsi
    pop rdx
    pop rax
    ret

; EAX = code, RSI = table of (code byte, zero-terminated name), ending with
; 0xFF -> RSI = name. CF if not listed.
hi_lookup_name:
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
hi_hexd        db '0123456789ABCDEF'
hi_w_cpu       db 'cpu', 0
hi_w_pci       db 'pci', 0
hi_w_acpi      db 'acpi', 0
hi_w_smbios    db 'smbios', 0
hi_s_usage     db 'Usage: run hwinfo.bin [cpu | smbios | pci | acpi]', 10, 0
hi_s_more      db '-- more: press a key (q to quit) --', 0
hi_s_t_cpu     db 'CPU', 0
hi_s_t_pci     db 'PCI devices', 0
hi_s_t_acpi    db 'ACPI', 0
hi_s_indent    db '  ', 0
hi_s_indent4   db '    ', 0
hi_s_indent9   db '         ', 0
hi_s_two       db '  ', 0
hi_s_open      db ' [', 0
hi_s_comma     db ', ', 0
hi_s_cpu_vendor db '  Vendor ', 0
hi_s_family    db ', family ', 0
hi_s_model     db ', model ', 0
hi_s_stepping  db ', stepping ', 0
hi_s_threads   db '  Logical processors per package: ', 0
hi_s_features  db '  Features: ', 0
hi_s_avx2      db 'AVX2 ', 0
hi_s_avx512    db 'AVX-512 ', 0
hi_s_vm        db '  Running in a virtual machine (hypervisor present)', 0
hi_feat1:                          ; bit, register (0 = EDX, 1 = ECX), name
    db 25, 0, 'SSE', 0, 0, 0, 0, 0
    db 26, 0, 'SSE2', 0, 0, 0, 0
    db 0, 1, 'SSE3', 0, 0, 0, 0
    db 9, 1, 'SSSE3', 0, 0, 0
    db 19, 1, 'SSE4.1', 0, 0
    db 20, 1, 'SSE4.2', 0, 0
    db 25, 1, 'AES', 0, 0, 0, 0, 0
    db 28, 1, 'AVX', 0, 0, 0, 0, 0
    db 0xFF
hi_s_ids_name  db 'pci.ids', 0
hi_s_ids_root  db '/pci.ids', 0
hi_s_ids_progs db '/programs/pci.ids', 0
hi_s_no_ids    db '  (pci.ids not found here, in / or in /programs: showing IDs only)', 0
hi_s_devices   db ' PCI functions found.', 0
hi_s_unknown_vendor db 'Unknown vendor ', 0
hi_s_unknown_device db 'unknown device', 0
hi_s_rev       db '] (rev ', 0
hi_s_subsys    db '         Subsystem: ', 0
hi_s_mem       db 'Memory ', 0
hi_s_64        db ' (64-bit', 0
hi_s_prefetch  db ' (prefetchable', 0
hi_s_prefetch2 db ', prefetchable', 0
hi_s_io        db 'I/O ports ', 0
hi_s_irq       db 'IRQ ', 0
hi_s_bridge    db 'Bridge to buses ', 0
hi_s_no_res    db 'No memory, I/O ports or IRQ', 0
hi_s_class     db 'Class ', 0
hi_s_no_acpi   db '  No ACPI tables found.', 0
hi_s_bad_acpi  db '  The ACPI tables look damaged.', 0
hi_s_rsdp      db '  RSDP at ', 0
hi_s_revision  db ', revision ', 0
hi_s_oem       db ', OEM ', 0
hi_s_tables    db '  Root table at ', 0
hi_s_tables2   db ' lists ', 0
hi_s_tables3   db ' tables:', 0
hi_s_tbl_head  db '  Name  Address     Length       OEM', 0
hi_s_bytes     db ' bytes  ', 0
hi_s_fadt      db '  FADT - power management', 0
hi_s_sci       db 'SCI interrupt ', 0
hi_s_smi       db 'SMI command port ', 0
hi_s_pm1a_evt  db 'PM1a event ports ', 0
hi_s_pm1a_cnt  db 'PM1a control ports ', 0
hi_s_pm_tmr    db 'PM timer port ', 0
hi_s_reset     db '    Reset register: ', 0
hi_s_io_port   db 'I/O port ', 0
hi_s_memory_at db 'memory ', 0
hi_s_value     db ', value ', 0
hi_s_hw_reduced db '    Hardware-reduced ACPI (no legacy power-management ports)', 0
hi_s_madt      db '  MADT - processors and interrupt controllers', 0
hi_s_cpus      db ' processors enabled, local APIC at ', 0
hi_s_ioapic    db '    I/O APIC ', 0
hi_s_at        db ' at ', 0
hi_s_gsi_base  db ', first interrupt ', 0
hi_s_override  db '    IRQ ', 0
hi_s_to_gsi    db ' is routed to interrupt ', 0
hi_s_active_high db ', active high', 0
hi_s_active_low  db ', active low', 0
hi_s_edge      db ', edge', 0
hi_s_level     db ', level', 0
hi_s_mcfg      db '  MCFG - PCI Express configuration space', 0
hi_s_ecam      db '    ', 0
hi_s_segment   db ', segment ', 0
hi_s_buses     db ', buses ', 0
hi_s_hpet      db '  HPET - high precision event timer at ', 0
hi_s_dsdt_note db '  (The DSDT holds the device tree as AML bytecode; it is listed, not decoded.)', 0

hi_s_t_smbios  db 'System (SMBIOS)', 0
hi_s_no_smbios db '  No SMBIOS table found.', 0
hi_s_bad_smbios db '  The SMBIOS table looks damaged.', 0
hi_s_smb_version db '  SMBIOS ', 0
hi_s_smb_at    db ', table at ', 0
hi_s_l_computer db '  Computer     ', 0
hi_s_l_family  db '  Family       ', 0
hi_s_l_serial  db '  Serial       ', 0
hi_s_l_board   db '  Motherboard  ', 0
hi_s_l_chassis db '  Case         ', 0
hi_s_l_bios    db '  BIOS         ', 0
hi_s_l_cpu     db '  Processor    ', 0
hi_s_l_memory  db '  Memory       ', 0
hi_s_l_slot    db '    ', 0
hi_s_space     db ' ', 0
hi_s_version_sep db ', version ', 0
hi_s_sku       db ', SKU ', 0
hi_s_type      db 'type ', 0
hi_s_by        db ', made by ', 0
hi_s_dated     db ', dated ', 0
hi_s_bios_rel  db ' (release ', 0
hi_s_colon     db ': ', 0
hi_s_empty_socket db 'empty socket', 0
hi_s_cores     db ' cores', 0
hi_s_slash     db ' / ', 0
hi_s_threads2  db ' threads', 0
hi_s_mhz_max   db ' MHz max', 0
hi_s_up_to     db 'up to ', 0
hi_s_in        db ' in ', 0
hi_s_slots     db ' slots', 0
hi_s_slot1     db ' slot', 0
hi_s_unknown_max db 'maximum unknown', 0
hi_s_slot      db 'Slot ', 0
hi_s_paren_open db ' (', 0
hi_s_unknown_size db 'unknown size', 0
hi_s_mts       db ' MT/s', 0
hi_s_running   db ' (running at ', 0
hi_s_empty     db 'empty', 0
hi_s_installed db '    Installed: ', 0
hi_s_of        db ' of ', 0
hi_s_slots_used db ' slots used', 0
hi_s_gb        db ' GB', 0
hi_s_mb        db ' MB', 0
hi_smb_order   db 1, 2, 3, 0, 4, 16, 17, 0xFF
hi_chassis_names:                  ; SMBIOS chassis types
    db 1, 'Other', 0, 2, 'Unknown', 0, 3, 'Desktop', 0
    db 4, 'Low-profile desktop', 0, 5, 'Pizza box', 0, 6, 'Mini tower', 0
    db 7, 'Tower', 0, 8, 'Portable', 0, 9, 'Laptop', 0, 10, 'Notebook', 0
    db 11, 'Handheld', 0, 12, 'Docking station', 0, 13, 'All-in-one', 0
    db 14, 'Sub-notebook', 0, 15, 'Space-saving', 0, 16, 'Lunch box', 0
    db 17, 'Server', 0, 23, 'Rack mount', 0, 24, 'Sealed-case PC', 0
    db 30, 'Tablet', 0, 31, 'Convertible', 0, 32, 'Detachable', 0
    db 33, 'IoT gateway', 0, 34, 'Embedded PC', 0, 35, 'Mini PC', 0
    db 36, 'Stick PC', 0, 0xFF
hi_memtype_names:                  ; SMBIOS memory types
    db 0x07, 'RAM', 0, 0x0F, 'SDRAM', 0, 0x12, 'DDR', 0, 0x13, 'DDR2', 0
    db 0x18, 'DDR3', 0, 0x1A, 'DDR4', 0, 0x1B, 'LPDDR', 0, 0x1C, 'LPDDR2', 0
    db 0x1D, 'LPDDR3', 0, 0x1E, 'LPDDR4', 0, 0x20, 'HBM', 0, 0x21, 'HBM2', 0
    db 0x22, 'DDR5', 0, 0x23, 'LPDDR5', 0, 0x24, 'HBM3', 0, 0xFF
hi_form_names:                     ; SMBIOS memory form factors
    db 0x09, 'DIMM', 0, 0x0B, 'soldered', 0, 0x0D, 'SO-DIMM', 0
    db 0x0F, 'FB-DIMM', 0, 0x10, 'die', 0, 0xFF
hi_smbios3_guid:                   ; F2FD1544-9794-4A2C-992E-E5BBCF20E394
    dd 0xF2FD1544
    dw 0x9794, 0x4A2C
    db 0x99, 0x2E, 0xE5, 0xBB, 0xCF, 0x20, 0xE3, 0x94
hi_smbios_guid:                    ; EB9D2D31-2D88-11D3-9A16-0090273FC14D
    dd 0xEB9D2D31
    dw 0x2D88, 0x11D3
    db 0x9A, 0x16, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D

hi_acpi20_guid:                    ; 8868E871-E4F1-11D3-BC22-0080C73C8881
    dd 0x8868E871
    dw 0xE4F1, 0x11D3
    db 0xBC, 0x22, 0x00, 0x80, 0xC7, 0x3C, 0x88, 0x81
hi_acpi10_guid:                    ; EB9D2D30-2D88-11D3-9A16-0090273FC14D
    dd 0xEB9D2D30
    dw 0x2D88, 0x11D3
    db 0x9A, 0x16, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D

align 8
hi_smb_base    dq 0
hi_smb_end     dq 0
hi_mem_total   dq 0
hi_mem_used    dd 0
hi_mem_slots   dd 0
hi_smb_major   db 0
hi_smb_minor   db 0
hi_smb_type    db 0
align 8
hi_args        dq 0
hi_ids         dq 0
hi_class_sec   dq 0
hi_dev_line    dq 0
hi_cols        dd 80
hi_page_rows   dd 20
hi_lines       dd 0
hi_lpos        dd 0
hi_line_color  dd 0xD8DEE9
hi_dev_count   dd 0
hi_tbl_count   dd 0
hi_cur         dd 0
hi_classreg    dd 0
hi_vid         dw 0
hi_did         dw 0
hi_hdr         db 0
hi_want        db 0
hi_sep         db 0
hi_vendor      times 16 db 0
hi_brand       times 52 db 0
hi_line        times hi_LINE_MAX + 4 db 0
