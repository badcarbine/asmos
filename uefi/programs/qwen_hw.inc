; =============================================================================
;  qwen_hw.inc - the HARDWARE panel (F4): temperatures and fan control
;
;  Fans are driven through the laptop's embedded controller (EC), ports
;  0x62 (data) / 0x66 (command, status), with the register map of the Acer
;  Nitro AN515-46 / -54 / -56 / -57 / -58 and AN517-55 (taken from the
;  acer-nitro-ec driver in github.com/Kaspral1/Acer-Nitro-Perfect-Fan, tested
;  on the AN515-54):
;      0x22  CPU fan mode: 0x04 auto, 0x0C manual, 0x08 full speed
;      0x21  GPU fan mode: 0x10 auto, 0x30 manual, 0x20 full speed
;      0x37  CPU fan duty, 0-100 %      0x3A  GPU fan duty
;      0x13  CPU fan RPM, low byte      0x14  high byte
;      0x15  GPU fan RPM, low byte      0x16  high byte
;      0xB0  CPU temperature (C)        0xB6  GPU temperature (C)
;  Nothing is written unless SMBIOS names one of those models. On exit the
;  fans are handed back to the firmware (auto).
; =============================================================================

FM_CURVE    equ 0               ; fan modes, in the panel's order
FM_MAX      equ 1
FM_FIXED    equ 2
FM_FIRM     equ 3
FM_N        equ 4
FAN_MIN     equ 20              ; the lowest fixed speed offered (%)
FAN_HOT     equ 90              ; at this temperature a fixed speed gives way to 100 %

EC_DATA     equ 0x62
EC_CMD      equ 0x66

; ---- EC access ----------------------------------------------------------------
; -> CF=1 if the EC stays busy (input buffer full)
ec_wait_in:
    push rcx
    mov ecx, 200000
.l:
    in al, EC_CMD
    test al, 2
    jz .ok
    pause
    dec ecx
    jnz .l
    pop rcx
    stc
    ret
.ok:
    pop rcx
    clc
    ret

; -> CF=1 if no byte arrives (output buffer empty)
ec_wait_out:
    push rcx
    mov ecx, 200000
.l:
    in al, EC_CMD
    test al, 1
    jnz .ok
    pause
    dec ecx
    jnz .l
    pop rcx
    stc
    ret
.ok:
    pop rcx
    clc
    ret

; CL = register -> AL = value, CF=1 on time-out
ec_read:
    call ec_wait_in
    jc .r
    mov al, 0x80                ; RD_EC
    out EC_CMD, al
    call ec_wait_in
    jc .r
    mov al, cl
    out EC_DATA, al
    call ec_wait_out
    jc .r
    in al, EC_DATA
    clc
.r:
    ret

; CL = register, DL = value -> CF=1 on time-out
ec_write:
    call ec_wait_in
    jc .r
    mov al, 0x81                ; WR_EC
    out EC_CMD, al
    call ec_wait_in
    jc .r
    mov al, cl
    out EC_DATA, al
    call ec_wait_in
    jc .r
    mov al, dl
    out EC_DATA, al
    clc
.r:
    ret

; CL = low register (high one follows) -> EAX = 16-bit value, or 0
ec_read16:
    push rbx
    call ec_read
    jc .no
    movzx ebx, al
    inc cl
    call ec_read
    jc .no
    movzx eax, al
    shl eax, 8
    or eax, ebx
    pop rbx
    ret
.no:
    xor eax, eax
    pop rbx
    ret

; ---- which computer -------------------------------------------------------------
; SMBIOS type 1 -> u_vendor, u_product (empty if there is no table)
smbios_system:
    push rbx
    push rsi
    push rdi
    push r12
    mov rax, [q_st]
    mov rcx, [rax + 104]        ; configuration tables: count, address
    mov rbx, [rax + 112]
    lea rsi, [smbios3_guid]
    call find_cfg
    jnc .v3
    lea rsi, [smbios_guid]
    call find_cfg
    jc .r
    cmp dword [rax], '_SM_'
    jne .r
    mov edx, [rax + 24]
    movzx ecx, word [rax + 22]
    jmp .have
.v3:
    cmp dword [rax], '_SM3'
    jne .r
    mov rdx, [rax + 16]
    mov ecx, [rax + 12]
.have:
    test rdx, rdx
    jz .r
    lea r12, [rdx + rcx]        ; end
    mov rbx, rdx
.l:
    lea rax, [rbx + 4]
    cmp rax, r12
    ja .r
    movzx ecx, byte [rbx + 1]
    cmp ecx, 4
    jb .r
    cmp byte [rbx], 127
    je .r
    cmp byte [rbx], 1           ; System Information
    je .sys
    lea rsi, [rbx + rcx]        ; past the strings: a double zero
.z:
    cmp rsi, r12
    jae .r
    cmp word [rsi], 0
    je .zn
    inc rsi
    jmp .z
.zn:
    lea rbx, [rsi + 2]
    jmp .l
.sys:
    movzx eax, byte [rbx + 4]   ; manufacturer string number
    lea rdi, [u_vendor]
    call smb_str
    movzx eax, byte [rbx + 5]   ; product name
    lea rdi, [u_product]
    call smb_str
.r:
    pop r12
    pop rdi
    pop rsi
    pop rbx
    ret

; RBX = structure, EAX = string number, RDI = 64-byte buffer
smb_str:
    mov byte [rdi], 0
    test eax, eax
    jz .r
    movzx ecx, byte [rbx + 1]
    lea rsi, [rbx + rcx]
.n:
    dec eax
    jz .cp
.s:
    cmp byte [rsi], 0
    je .e
    inc rsi
    jmp .s
.e:
    inc rsi
    cmp byte [rsi], 0           ; the end of the strings
    je .r
    jmp .n
.cp:
    mov ecx, 62
.c:
    lodsb
    test al, al
    jz .d
    cmp al, ' '
    jb .c
    stosb
    loop .c
.d:
    mov byte [rdi], 0
.r:
    ret

; RCX = tables, RBX = table array, RSI = GUID -> RAX = its pointer, CF=1 if none
find_cfg:
    push rbx
    push rcx
.l:
    test rcx, rcx
    jz .nf
    mov rax, [rbx]
    cmp rax, [rsi]
    jne .n
    mov rax, [rbx + 8]
    cmp rax, [rsi + 8]
    jne .n
    mov rax, [rbx + 16]
    pop rcx
    pop rbx
    clc
    ret
.n:
    add rbx, 24
    dec rcx
    jmp .l
.nf:
    pop rcx
    pop rbx
    stc
    ret

; At start: is this a laptop whose fans we know? -> u_fan_ok
fan_init:
    push rbx
    call smbios_system
    lea rsi, [u_vendor]
    lea rdi, [w_acer]
    call contains_ci
    jne .r
    lea rbx, [fan_models]
.m:
    cmp byte [rbx], 0
    je .r
    lea rsi, [u_product]
    mov rdi, rbx
    call contains_ci
    je .known
.skip:
    inc rbx
    cmp byte [rbx - 1], 0
    jne .skip
    jmp .m
.known:
    mov cl, 0x22                ; and the EC answers
    call ec_read
    jc .r
    mov byte [u_fan_ok], 1
    call fan_update
.r:
    pop rbx
    ret

; ---- the fans --------------------------------------------------------------------
; EAX = temperature (C) -> EAX = duty from the curve (%), straight lines
; between the points
fan_curve:
    push rbx
    push rcx
    push rdx
    lea rbx, [curve_pts]
    movzx ecx, byte [rbx]
    cmp eax, ecx
    jg .seg
    movzx eax, byte [rbx + 1]   ; below the first point
    jmp .r
.seg:
    movzx ecx, byte [rbx + 2]   ; next point's temperature
    test ecx, ecx
    jz .last
    cmp eax, ecx
    jle .in
    add rbx, 2
    jmp .seg
.in:                            ; between (t0, d0) and (t1, d1)
    movzx edx, byte [rbx]       ; t0
    sub eax, edx                ; t - t0
    sub ecx, edx                ; t1 - t0
    movzx edx, byte [rbx + 3]
    movzx ebx, byte [rbx + 1]
    sub edx, ebx                ; d1 - d0
    imul eax, edx
    cdq
    idiv ecx
    add eax, ebx
    jmp .r
.last:
    movzx eax, byte [rbx + 1]
.r:
    pop rdx
    pop rcx
    pop rbx
    ret

; Once a second (and when the mode changes): read the fans and temperatures,
; then set the fans for the mode
fan_update:
    push rbx
    cmp byte [u_fan_ok], 0
    je .r
    mov cl, 0x13
    call ec_read16
    mov [u_rpm_cpu], eax
    mov cl, 0x15
    call ec_read16
    mov [u_rpm_gpu], eax
    mov cl, 0xB0
    call ec_read
    movzx eax, al
    jnc .t1
    xor eax, eax
.t1:
    mov [u_ec_tcpu], eax
    mov cl, 0xB6
    call ec_read
    movzx eax, al
    jnc .t2
    xor eax, eax
.t2:
    mov [u_ec_tgpu], eax
    call hot_temp               ; -> EAX = the hottest sensible reading
    mov [u_fan_t], eax
    mov ebx, [u_fan_mode]
    cmp ebx, FM_FIRM
    je .firm
    cmp ebx, FM_MAX
    je .max
    cmp ebx, FM_FIXED
    je .fixed
    call fan_curve              ; curve: up at once, down by 3 % a second
    mov ecx, [u_fan_duty]
    sub ecx, 3
    cmp eax, ecx
    jge .set
    mov eax, ecx
    jmp .set
.fixed:
    mov ecx, eax
    mov eax, [u_fan_fixed]
    cmp ecx, FAN_HOT            ; too hot for the chosen speed
    jl .set
    mov eax, 100
.set:
    cmp eax, 100
    jle .s1
    mov eax, 100
.s1:
    cmp eax, 0
    jge .s2
    xor eax, eax
.s2:
    mov [u_fan_duty], eax
    mov ebx, eax
    mov cl, 0x22                ; manual mode (written every time: the EC
    mov dl, 0x0C                ; must not drift back), then the duty
    call ec_write
    mov cl, 0x21
    mov dl, 0x30
    call ec_write
    mov cl, 0x37
    mov dl, bl
    call ec_write
    mov cl, 0x3A
    mov dl, bl
    call ec_write
    jmp .r
.max:
    mov dword [u_fan_duty], 100
    mov cl, 0x22
    mov dl, 0x08
    call ec_write
    mov cl, 0x21
    mov dl, 0x20
    call ec_write
    jmp .r
.firm:
    mov dword [u_fan_duty], -1
    call fan_auto
.r:
    pop rbx
    ret

; -> EAX = the highest of the CPU's own sensor and the EC's readings that
; look real (10-120 C)
hot_temp:
    xor eax, eax
    mov ecx, [u_temp]
    call .take
    mov ecx, [u_ec_tcpu]
    call .take
    mov ecx, [u_ec_tgpu]
.take:
    cmp ecx, 10
    jl .x
    cmp ecx, 120
    jg .x
    cmp ecx, eax
    jle .x
    mov eax, ecx
.x:
    ret

; Fans back to the firmware
fan_auto:
    cmp byte [u_fan_ok], 0
    je .r
    mov cl, 0x22
    mov dl, 0x04
    call ec_write
    mov cl, 0x21
    mov dl, 0x10
    call ec_write
.r:
    ret

; EAX = FM_* -> set, applied and remembered
fan_set_mode:
    mov [u_fan_mode], eax
    mov [u_hwsel], eax
    call fan_update
    call ui_save_cfg
    mov byte [u_panel_dirty], 1
    ret

; RSI = "curve" / "max" / "auto" / a number (%) -> RSI = result text
fan_command:
    push rbx
    cmp byte [u_fan_ok], 0
    je .none
    lea rdi, [w_curve]
    call prefix
    mov eax, FM_CURVE
    je .mode
    lea rdi, [w_max]
    call prefix
    mov eax, FM_MAX
    je .mode
    lea rdi, [w_auto]
    call prefix
    mov eax, FM_FIRM
    je .mode
    movzx eax, byte [rsi]
    sub eax, '0'
    cmp eax, 9
    ja .usage
    call get_num
    call fan_clamp
    mov [u_fan_fixed], eax
    mov eax, FM_FIXED
.mode:
    call fan_set_mode
    call fan_state_text
    jmp .r
.usage:
    lea rsi, [s_fan_usage]
    jmp .r
.none:
    lea rsi, [s_fan_none]
.r:
    pop rbx
    ret

; EAX = % -> FAN_MIN..100
fan_clamp:
    cmp eax, FAN_MIN
    jge .a
    mov eax, FAN_MIN
.a:
    cmp eax, 100
    jle .b
    mov eax, 100
.b:
    ret

; -> RSI = "Fans: temperature curve (now 45 %), 78 C" (in u_sb)
fan_state_text:
    call sb_reset
    SB 'Fans: '
    call fan_mode_name
    call sb_s
    cmp dword [u_fan_duty], 0
    jl .t
    SB ', now '
    mov eax, [u_fan_duty]
    call sb_dec
    SB ' %'
.t:
    SB ', hottest sensor '
    mov eax, [u_fan_t]
    call sb_dec
    SB ' C.'
    lea rsi, [u_sb]
    ret

; -> RSI = name of the current mode
fan_mode_name:
    mov eax, [u_fan_mode]
    lea rsi, [fan_mode_names]
    mov eax, [rsi + rax * 4]
    add rsi, rax
    ret

; Left / Right on the panel: EAX = +5 or -5
fan_nudge:
    cmp byte [u_fan_ok], 0
    je .r
    add eax, [u_fan_fixed]
    call fan_clamp
    mov [u_fan_fixed], eax
    mov eax, FM_FIXED
    call fan_set_mode
.r:
    ret

; Enter on the panel: the selected mode
fan_enter:
    cmp byte [u_fan_ok], 0
    je .r
    mov eax, [u_hwsel]
    call fan_set_mode
    call fan_state_text
    mov ah, K_TOOL
    call notify
.r:
    ret

; ---- F4: hardware ------------------------------------------------------------------
panel_hw:
    push rbx
    push r12
    lea rdx, [s_h_computer]
    call phead
    call sb_reset
    lea rsi, [u_vendor]
    call sb_s
    SB ' '
    lea rsi, [u_product]
    call sb_s
    cmp byte [u_product], 0
    jne .pn
    call sb_reset
    SB '(no SMBIOS name)'
.pn:
    mov r8d, [u_col]
    call pline
    lea rdx, [s_h_temps]
    call phead
    call sb_reset
    SB 'CPU package '
    mov eax, [u_temp]
    call sb_temp
    cmp byte [u_fan_ok], 0
    je .t1
    SB ' | EC: CPU '
    mov eax, [u_ec_tcpu]
    call sb_temp
    SB ', GPU '
    mov eax, [u_ec_tgpu]
    call sb_temp
.t1:
    mov r8d, [u_col]
    call pline
    call hot_temp               ; a meter up to 100 C
    mov r12d, eax
    mov ecx, 12
    add ecx, 6
    call room
    jc .r
    mov edi, [u_px]
    mov esi, [u_py]
    add esi, 2
    mov edx, [u_pw]
    sub edx, 80
    mov ecx, 12
    mov eax, r12d
    imul eax, eax, 10
    cmp eax, 1000
    jle .tm
    mov eax, 1000
.tm:
    mov r8d, [u_col + 16]
    cmp r12d, 85
    jl .tc
    mov r8d, 0xE04848
.tc:
    call meter
    call sb_reset
    mov eax, r12d
    call sb_temp
    mov edi, [u_px]
    add edi, [u_pw]
    sub edi, 72
    mov esi, [u_py]
    mov r8d, [u_col]
    call text_sb
    add dword [u_py], 20
    lea rdx, [s_h_fans]
    call phead
    cmp byte [u_fan_ok], 0
    jne .fans
    lea rsi, [s_fan_none]       ; not a computer we know
    call wrap_lines
    jmp .r
.fans:
    call sb_reset
    SB 'CPU fan '
    mov eax, [u_rpm_cpu]
    call sb_dec
    SB ' rpm | GPU fan '
    mov eax, [u_rpm_gpu]
    call sb_dec
    SB ' rpm'
    mov r8d, [u_col]
    call pline
    call sb_reset
    SB 'Duty '
    cmp dword [u_fan_duty], 0
    jge .d
    SB 'set by the firmware'
    jmp .dd
.d:
    mov eax, [u_fan_duty]
    call sb_dec
    SB ' % (both fans)'
.dd:
    mov r8d, [u_col]
    call pline
    cmp dword [u_fan_duty], 0   ; duty meter
    jl .nod
    mov ecx, 18
    call room
    jc .r
    mov edi, [u_px]
    mov esi, [u_py]
    add esi, 2
    mov edx, [u_pw]
    sub edx, 80
    mov ecx, 12
    mov eax, [u_fan_duty]
    imul eax, eax, 10
    mov r8d, [u_col + 12]
    call meter
    add dword [u_py], 20
.nod:
    lea rdx, [s_h_fanmode]
    call phead
    call sb_reset
    SB 'Tab here, Up/Down, Enter sets it; Left/Right: fixed speed'
    call sb_wrap
    xor ebx, ebx
.m:
    cmp ebx, FM_N
    jae .curve
    call sb_reset
    SB '  '
    cmp ebx, [u_fan_mode]
    jne .nm
    call sb_reset
    SB '> '
.nm:
    mov eax, ebx
    lea rsi, [fan_mode_names]
    mov eax, [rsi + rax * 4]
    add rsi, rax
    call sb_s
    cmp ebx, FM_FIXED
    jne .ln
    SB ': '
    mov eax, [u_fan_fixed]
    call sb_dec
    SB ' %'
.ln:
    mov r8d, [u_col]
    cmp ebx, [u_hwsel]
    jne .ns
    mov ecx, 16
    call room
    jc .r
    push r8
    mov edi, [u_px]
    mov esi, [u_py]
    mov edx, [u_pw]
    mov r8d, [u_col + 24]
    cmp byte [u_focus], 0
    jne .sel
    mov r8d, [u_col + 28]
.sel:
    call rect
    pop r8
    mov r8d, [u_col + 32]
.ns:
    call pline
    inc ebx
    jmp .m
.curve:
    call sb_reset               ; the curve, in one line
    SB 'Curve:'
    lea rbx, [curve_pts]
.c:
    movzx eax, byte [rbx]
    test eax, eax
    jz .ce
    SB ' '
    call sb_dec
    SB 'C '
    movzx eax, byte [rbx + 1]
    call sb_dec
    SB '%'
    add rbx, 2
    jmp .c
.ce:
    SB '. A fixed speed gives way to 100 % at 90 C.'
    call sb_wrap
.r:
    pop r12
    pop rbx
    ret

; EAX = C -> "78 C", or "-" if there is no reading
sb_temp:
    cmp eax, 10
    jl .no
    call sb_dec
    SB ' C'
    ret
.no:
    SB '-'
    ret

; u_sb as panel lines (dim), broken at spaces to fit
sb_wrap:
    push rdi
    lea rsi, [u_sb]
    lea rdi, [u_wrapbuf]
    call strcpy
    mov byte [rdi], 0
    lea rsi, [u_wrapbuf]
    call wrap_lines
    pop rdi
    ret

; RSI = text: as panel lines, broken at spaces to fit
wrap_lines:
    push rbx
    push r12
    mov r12d, [u_pw]
    shr r12d, 3
    dec r12d
.line:
    cmp byte [rsi], 0
    je .r
    call sb_reset
    xor ecx, ecx                ; chars in this line
    xor ebx, ebx                ; where the last space was (in the text)
.c:
    mov al, [rsi + rcx]
    test al, al
    jz .out
    cmp al, ' '
    jne .ns
    mov ebx, ecx
.ns:
    inc ecx
    cmp ecx, r12d
    jb .c
    test ebx, ebx               ; too long: back to the last space
    jz .out
    mov ecx, ebx
.out:
    push rcx
.cp:
    test ecx, ecx
    jz .cpd
    lodsb
    call sb_c
    dec ecx
    jmp .cp
.cpd:
    pop rcx
    cmp byte [rsi], ' '
    jne .pl
    inc rsi
.pl:
    mov r8d, [u_col + 8]
    call pline
    jmp .line
.r:
    pop r12
    pop rbx
    ret

; ---- data -----------------------------------------------------------------------------
smbios3_guid:                   ; F2FD1544-9794-4A2C-992E-E5BBCF20E394
    dd 0xF2FD1544
    dw 0x9794, 0x4A2C
    db 0x99, 0x2E, 0xE5, 0xBB, 0xCF, 0x20, 0xE3, 0x94
smbios_guid:                    ; EB9D2D31-2D88-11D3-9A16-0090273FC14D
    dd 0xEB9D2D31
    dw 0x2D88, 0x11D3
    db 0x9A, 0x16, 0x00, 0x90, 0x27, 0x3F, 0xC1, 0x4D

; temperature (C), duty (%) pairs, rising; 0 ends
curve_pts   db 45, 25,  55, 35,  65, 50,  72, 65,  78, 80,  84, 100,  0, 0

fan_models  db 'AN515-46', 0, 'AN515-54', 0, 'AN515-56', 0, 'AN515-57', 0
            db 'AN515-58', 0, 'AN517-55', 0, 0
w_acer      db 'acer', 0
w_curve     db 'curve', 0
w_max       db 'max', 0
w_auto      db 'auto', 0
w_fan_eq    db 'fan=', 0

fan_mode_names:
    dd fm0 - fan_mode_names, fm1 - fan_mode_names
    dd fm2 - fan_mode_names, fm3 - fan_mode_names
fm0         db 'Temperature curve (faster as it heats up)', 0
fm1         db 'Full speed', 0
fm2         db 'Fixed speed', 0
fm3         db 'Firmware (the laptop decides)', 0
fm_cfg_names:                   ; as written to \qwen.cfg
    dd fc0 - fm_cfg_names, fc1 - fm_cfg_names
    dd fc2 - fm_cfg_names, fc3 - fm_cfg_names
fc0         db 'curve', 0
fc1         db 'max', 0
fc2         db 'fixed', 0
fc3         db 'auto', 0

s_h_computer db 'COMPUTER', 0
s_h_temps   db 'TEMPERATURES', 0
s_h_fans    db 'FANS', 0
s_h_fanmode db 'FAN MODE', 0
s_fan_none  db 'Fan control is not available here: it needs an Acer Nitro AN515-46, '
            db '-54, -56, -57, -58 or AN517-55 (their embedded controller is known). '
            db 'The fans stay under the firmware.', 0
s_fan_usage db 'Usage: /fan curve | max | auto | 20-100 (a fixed speed in %).', 0

align 4
u_fan_mode  dd FM_CURVE
u_fan_fixed dd 60
u_fan_duty  dd -1
u_fan_t     dd 0
u_hwsel     dd FM_CURVE
u_rpm_cpu   dd 0
u_rpm_gpu   dd 0
u_ec_tcpu   dd 0
u_ec_tgpu   dd 0
u_fan_ok    db 0
u_vendor    times 64 db 0
u_product   times 64 db 0
u_wrapbuf   times 260 db 0
