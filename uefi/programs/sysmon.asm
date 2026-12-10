; =============================================================================
;  sysmon.asm - the system monitor behind the terminal's F3 and F4 tabs
;
;  run /programs/sysmon.bin        SysMon page: fans, processor, memory,
;                                  network, battery and USB, live
;  run /programs/sysmon.bin hw     Hardware page: computer, firmware,
;                                  processor, memory, screen, temperatures
;
;  F3 / F4 switch pages, Esc (or q) goes back to the terminal.
;  Nothing is written to any device: the embedded controller is only read,
;  and only on the Acer Nitro models whose register map is known.
;
;  Build: nasm -f bin sysmon.asm -o sysmon.bin
; =============================================================================
%include "asmos.inc"

BS_ALLOC_POOL   equ 64
BS_FREE_POOL    equ 72
BS_HANDLE_PROT  equ 152
BS_STALL        equ 248
BS_LOCATE_HBUF  equ 312
BS_LOCATE_PROT  equ 320

EC_DATA     equ 0x62
EC_CMD      equ 0x66

STRIP_H     equ 6 + 20 + 4      ; the tab strip under the menu bar
LINE_H      equ 20
LABEL_W     equ 150
BAR_W       equ 220
MAX_USB     equ 24
USB_ENT     equ 64              ; handle 8, vid 2, pid 2, class 1, seen 1,
                                ; pad 2, new-until 8, name 40
MAX_NET     equ 4
NEW_SECS    equ 10              ; how long a newly plugged USB device is marked

%macro GUID 11
    dd %1
    dw %2, %3
    db %4, %5, %6, %7, %8, %9, %10, %11
%endmacro

; string builder shortcuts
%macro SB 1
    jmp %%skip
%%str db %1, 0
%%skip:
    push rsi
    lea rsi, [%%str]
    call sb_str
    pop rsi
%endmacro

; =============================================================================
start:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov [args], rsi
    api SYSTEM_TABLE
    mov [st], rax
    mov rcx, [rax + 96]
    mov [bs], rcx
    mov rcx, [rax + 88]
    mov [rt], rcx
    mov qword [efi_a7], 0

    ; page from the arguments: "hw" = Hardware
    mov rsi, [args]
    test rsi, rsi
    jz .np
    lea rdi, [w_hw]
    call contains_ci
    jne .np
    mov dword [page], 1
.np:
    lea rdi, [colors]
    api UI_COLORS

    call tsc_rate
    call alloc_scratch
    call smb_init
    call system_info
    call cpu_init
    call fan_init
    call mp_count
    call meminfo
    mov byte [usb_first], 1
    call usb_scan
    mov byte [usb_first], 0
    call net_scan
    call sample                 ; the first sample only sets the baselines
    mov byte [have_sample], 0

    call draw_all
    call now
    mov [last_t], rax
.loop:
    api KEY_FULL
    test rax, rax
    jz .idle
    mov ecx, eax
    shr eax, 16
    and ecx, 0xFFFF
    cmp eax, 23                 ; Esc
    je .quit
    cmp ecx, 'q'
    je .quit
    cmp ecx, 'Q'
    je .quit
    cmp eax, 13                 ; F3
    je .p0
    cmp eax, 14                 ; F4
    je .p1
    jmp .loop
.p0:
    mov dword [page], 0
    call draw_all
    jmp .loop
.p1:
    mov dword [page], 1
    call draw_all
    jmp .loop
.idle:
    call now
    mov rcx, rax
    sub rcx, [last_t]
    cmp rcx, [hz]
    jb .wait
    mov [last_t], rax
    inc dword [ticks]
    call sample
    test dword [ticks], 1       ; USB and network every 2 s
    jnz .nd
    call usb_scan
    call net_scan
.nd:
    call draw_all
    jmp .loop
.wait:
    ; let the processor rest until the next timer tick (the firmware's
    ; timer interrupt wakes it), so "busy" shows what is really running
    pushfq
    pop rax
    test eax, 1 << 9
    jz .loop
    hlt
    jmp .loop
.quit:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; =============================================================================
;  UEFI calls: RAX = function, RCX RDX R8 R9, R10 R11 = 5th and 6th arguments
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

; -> RAX = time-stamp counter
now:
    rdtsc
    shl rdx, 32
    or rax, rdx
    ret

tsc_rate:
    call now
    mov r12, rax
    mov ecx, 50000              ; 50 ms
    mov rax, [bs]
    mov rax, [rax + BS_STALL]
    call efi
    call now
    sub rax, r12
    imul rax, rax, 20
    mov [hz], rax
    ret

; a 64 KB buffer for the memory map
alloc_scratch:
    mov ecx, 2                  ; EfiLoaderData
    mov edx, 0x10000
    lea r8, [scratch]
    mov rax, [bs]
    mov rax, [rax + BS_ALLOC_POOL]
    call efi
    test rax, rax
    jz .r
    mov qword [scratch], 0
.r:
    ret

; RSI = text, RDI = word -> ZF=1 if the text contains the word (any case)
contains_ci:
    push rsi
    push rax
    push rcx
    cmp byte [rdi], 0
    je .no
.s:
    cmp byte [rsi], 0
    je .no
    xor ecx, ecx
.c:
    mov al, [rdi + rcx]
    test al, al
    jz .yes
    mov ah, [rsi + rcx]
    test ah, ah
    jz .no
    or al, 0x20
    or ah, 0x20
    cmp al, ah
    jne .n
    inc ecx
    jmp .c
.n:
    inc rsi
    jmp .s
.yes:
    xor eax, eax
    jmp .r
.no:
    or eax, 1
.r:
    pop rcx
    pop rax
    pop rsi
    ret

; RSI = UTF-16 text, RDI = buffer, ECX = room -> ASCII copy
w2a:
    test rsi, rsi
    jz .e
.l:
    cmp ecx, 1
    jbe .e
    movzx eax, word [rsi]
    test eax, eax
    jz .e
    add rsi, 2
    cmp eax, 0x7E
    ja .l
    cmp eax, ' '
    jb .l
    stosb
    dec ecx
    jmp .l
.e:
    mov byte [rdi], 0
    ret

; =============================================================================
;  string builder (sbuf)
sb_reset:
    lea rax, [sbuf]
    mov [sb_p], rax
    mov byte [rax], 0
    ret

; AL = character
sb_ch:
    push rdi
    push rcx
    mov rdi, [sb_p]
    lea rcx, [sbuf + 250]
    cmp rdi, rcx
    jae .r
    stosb
    mov byte [rdi], 0
    mov [sb_p], rdi
.r:
    pop rcx
    pop rdi
    ret

; RSI = zero-terminated text
sb_str:
    push rsi
    push rcx
.l:
    lodsb
    test al, al
    jz .e
    call sb_ch
    jmp .l
.e:
    pop rcx
    pop rsi
    ret

; RAX = unsigned number
sb_dec:
    push rbx
    push rdx
    push rcx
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
    push rcx
    call sb_ch
    pop rcx
    dec ecx
    jnz .o
    pop rcx
    pop rdx
    pop rbx
    ret

; RAX = value * 10 -> "x.y"
sb_dec1:
    push rdx
    push rbx
    xor edx, edx
    mov ebx, 10
    div rbx
    push rdx
    call sb_dec
    mov al, '.'
    call sb_ch
    pop rax
    add al, '0'
    call sb_ch
    pop rbx
    pop rdx
    ret

; RAX = value * 100 -> "x.yy"
sb_dec2:
    push rdx
    push rbx
    xor edx, edx
    mov ebx, 100
    div rbx
    push rdx
    call sb_dec
    mov al, '.'
    call sb_ch
    pop rax
    xor edx, edx
    mov ebx, 10
    div rbx
    push rdx
    add al, '0'
    call sb_ch
    pop rax
    add al, '0'
    call sb_ch
    pop rbx
    pop rdx
    ret

; RAX = bytes -> "x.y GB" or "x MB"
sb_bytes:
    push rax
    cmp rax, 1 << 30
    jb .mb
    imul rax, rax, 10
    shr rax, 30
    call sb_dec1
    SB ' GB'
    pop rax
    ret
.mb:
    shr rax, 20
    call sb_dec
    SB ' MB'
    pop rax
    ret

; RAX = bytes per second
sb_rate:
    push rax
    cmp rax, 1024
    jae .k
    call sb_dec
    SB ' B/s'
    pop rax
    ret
.k:
    cmp rax, 1 << 20
    jae .m
    imul rax, rax, 10
    shr rax, 10
    call sb_dec1
    SB ' KB/s'
    pop rax
    ret
.m:
    imul rax, rax, 10
    shr rax, 20
    call sb_dec1
    SB ' MB/s'
    pop rax
    ret

; AL = byte -> two hex digits
sb_hex2:
    push rax
    shr al, 4
    call .dig
    pop rax
    push rax
    and al, 15
    call .dig
    pop rax
    ret
.dig:
    and al, 15
    add al, '0'
    cmp al, '9'
    jbe .o
    add al, 'A' - '9' - 1
.o:
    jmp sb_ch

; AX = 16 bits -> four hex digits
sb_hex4:
    push rax
    mov al, ah
    call sb_hex2
    pop rax
    push rax
    call sb_hex2
    pop rax
    ret

; =============================================================================
;  drawing
;  EDI x, ESI y, RDX text, R8D colour (transparent, up to the window edge)
txt:
    push rcx
    push r9
    push rax
    mov ecx, [win + 28]         ; characters that fit before the right edge
    add ecx, [win + 36]
    sub ecx, edi
    sub ecx, 8
    sar ecx, 3
    jle .r
    mov r9, -1
    api UI_TEXT
.r:
    pop rax
    pop r9
    pop rcx
    ret

; the string being built, at EDI, ESI in R8D
txt_sb:
    lea rdx, [sbuf]
    jmp txt

; R12D = y: is there room for one more line? -> CF=1 if not
room:
    mov eax, [win + 32]
    add eax, [win + 40]
    sub eax, 18
    cmp eax, r12d
    ret                         ; CF=1 when y > bottom

; RSI = heading text: a heading line in the highlight colour, then a rule
heading:
    call room
    jc .r
    add r12d, 6
    mov edi, r13d
    mov rdx, rsi
    mov esi, r12d
    mov r8d, [colors + 12]      ; the terminal's green, drawn twice: bold
    call txt
    inc edi
    call txt
    dec edi
    ; a thin line after the heading text
    call g_len
    lea edi, [r13d + eax * 8 + 8]
    lea esi, [r12d + 8]
    mov edx, [win + 28]
    add edx, [win + 36]
    sub edx, 12
    sub edx, edi
    jle .n
    mov ecx, 1
    mov r8d, [colors + 36]
    api RECT
.n:
    add r12d, LINE_H
.r:
    ret

; RDX = text -> EAX = length
g_len:
    xor eax, eax
.l:
    cmp byte [rdx + rax], 0
    je .r
    inc eax
    jmp .l
.r:
    ret

; One measured line: RSI = label, EAX = bar 0..1000 (-1: no bar), the
; value text in sbuf. Advances R12D.
meter_line:
    push rbx
    mov ebx, eax
    call room
    jc .r
    lea edi, [r13d + 12]
    mov esi, r12d
    mov rdx, [lbl]
    mov r8d, [colors]
    call txt
    lea edi, [r13d + LABEL_W]
    cmp ebx, -1
    je .nobar
    mov esi, r12d
    inc esi
    mov edx, BAR_W
    mov ecx, ebx
    xor r8d, r8d
    api UI_PROGRESS
    add edi, BAR_W + 12
.nobar:
    mov esi, r12d
    mov r8d, [colors]
    call txt_sb
    add r12d, LINE_H
.r:
    pop rbx
    ret

; A dim note line (sbuf), indented, wrapped to the window width
note_line:
    push rbx
    push r14
    lea rbx, [sbuf]
    mov r14d, [win + 36]        ; characters per line
    sub r14d, 24
    shr r14d, 3
    cmp r14d, 20
    jge .l
    mov r14d, 20
.l:
    call room
    jc .r
    mov rdx, rbx
    call g_len
    test eax, eax
    jz .r
    cmp eax, r14d
    jbe .last
    mov ecx, r14d               ; break at the last space that fits
.sp:
    cmp byte [rbx + rcx], ' '
    je .cut
    dec ecx
    jnz .sp
    mov ecx, r14d
.cut:
    mov al, [rbx + rcx]
    mov byte [rbx + rcx], 0
    push rcx
    push rax
    lea edi, [r13d + 12]
    mov esi, r12d
    mov rdx, rbx
    mov r8d, [colors + 8]
    call txt
    pop rax
    pop rcx
    mov [rbx + rcx], al
    add rbx, rcx
.skipsp:
    cmp byte [rbx], ' '
    jne .nx
    inc rbx
    jmp .skipsp
.nx:
    add r12d, LINE_H - 2
    jmp .l
.last:
    lea edi, [r13d + 12]
    mov esi, r12d
    mov rdx, rbx
    mov r8d, [colors + 8]
    call txt
    add r12d, LINE_H - 2
.r:
    pop r14
    pop rbx
    ret

; label + value text, no bar
%macro LINE 1
    lea rax, [%1]
    mov [lbl], rax
    mov eax, -1
    call meter_line
%endmacro
; label + bar (EAX) + value text
%macro METER 1
    push rax
    lea rax, [%1]
    mov [lbl], rax
    pop rax
    call meter_line
%endmacro

; The whole screen: desktop, menu bar, tabs, the page's window
draw_all:
    push rbx
    push r12
    push r13
    push r14
    api SCREEN_SIZE
    mov [scr_w], eax
    mov [scr_h], edx
    api UI_DESKTOP
    ; menu bar: the page name, the clock on the right
    call clock_text
    lea rdi, [s_mb_sysmon]
    cmp dword [page], 0
    je .mb
    lea rdi, [s_mb_hw]
.mb:
    lea rsi, [clockbuf]
    api UI_MENUBAR
    mov [mb_h], eax
    ; the tab strip: buttons on the right, like the terminal's
    mov r13d, [scr_w]
    sub r13d, 8
    lea rdx, [s_tb_back]
    xor r9d, r9d
    call tab_btn
    sub r13d, 10
    lea rdx, [s_tb_hw]
    xor r9d, r9d
    cmp dword [page], 1
    sete r9b
    call tab_btn
    lea rdx, [s_tb_sys]
    xor r9d, r9d
    cmp dword [page], 0
    sete r9b
    call tab_btn
    ; the window
    mov dword [win], 16
    mov eax, [mb_h]
    add eax, STRIP_H + 6
    mov [win + 4], eax
    mov eax, [scr_w]
    sub eax, 32
    mov [win + 8], eax
    mov eax, [scr_h]
    sub eax, [win + 4]
    sub eax, 12
    mov [win + 12], eax
    lea rax, [s_t_sysmon]
    cmp dword [page], 0
    je .t
    lea rax, [s_t_hw]
.t:
    mov [win + 16], rax
    mov dword [win + 24], 1
    lea rdi, [win]
    api UI_FRAME
    mov edi, [win + 28]
    mov esi, [win + 32]
    mov edx, [win + 36]
    mov ecx, [win + 40]
    mov r8d, [colors + 20]
    api RECT
    mov r13d, [win + 28]
    add r13d, 8
    mov r12d, [win + 32]
    add r12d, 2
    cmp dword [page], 0
    jne .hw
    call page_sysmon
    jmp .fl
.hw:
    call page_hw
.fl:
    xor edi, edi
    xor esi, esi
    mov edx, [scr_w]
    mov ecx, [scr_h]
    api UI_FLUSH
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; RDX = text, R9D = pressed; drawn right to left from R13D
tab_btn:
    call g_len
    lea ecx, [eax * 8 + 28]
    sub r13d, ecx
    mov edi, r13d
    mov esi, [mb_h]
    add esi, 6
    mov r8d, r9d
    xor r9d, r9d
    api UI_BUTTON
    sub r13d, 4
    ret

; "HH:MM" from the firmware clock -> clockbuf
clock_text:
    lea rcx, [efitime]
    xor edx, edx
    mov rax, [rt]
    mov rax, [rax + 24]         ; GetTime
    call efi
    mov byte [clockbuf], 0
    test rax, rax
    jnz .r
    call sb_reset
    movzx eax, byte [efitime + 4]
    call two
    mov al, ':'
    call sb_ch
    movzx eax, byte [efitime + 5]
    call two
    lea rsi, [sbuf]
    lea rdi, [clockbuf]
    mov ecx, 16
    rep movsb
.r:
    ret
two:
    cmp eax, 10
    jae sb_dec
    push rax
    mov al, '0'
    call sb_ch
    pop rax
    jmp sb_dec

; =============================================================================
;  SysMon page
page_sysmon:
    ; ---- processor ----
    lea rsi, [s_h_cpu]
    call heading
    call sb_reset
    cmp byte [has_aperf], 0
    je .nobusy
    cmp byte [have_sample], 0
    je .nobusy
    mov eax, [busy10]
    call sb_dec1
    SB ' %'
    mov eax, [busy10]
    METER s_l_busy
    jmp .clk
.nobusy:
    SB 'not measurable here (no APERF/MPERF counters)'
    LINE s_l_busy
.clk:
    call sb_reset
    cmp byte [has_aperf], 0
    je .nclk
    cmp dword [mhz], 0
    je .nclk
    mov eax, [mhz]
    xor edx, edx
    mov ecx, 10
    div ecx
    call sb_dec2
    SB ' GHz'
    mov ecx, [mhz_max]          ; of the processor's top clock (MHz * 10),
    imul ecx, ecx, 10           ; or the fastest seen
    test ecx, ecx
    jnz .cm
    mov ecx, [mhz_seen]
.cm:
    test ecx, ecx
    jz .nclk2
    mov eax, [mhz]
    imul eax, eax, 1000
    xor edx, edx
    div ecx
    cmp eax, 1000
    jbe .ck
    mov eax, 1000
.ck:
    METER s_l_clock
    jmp .tmp
.nclk2:
    LINE s_l_clock
    jmp .tmp
.nclk:
    mov rax, [hz]               ; at least the time-stamp counter's rate
    xor edx, edx
    mov ecx, 10000000
    div rcx
    call sb_dec2
    SB ' GHz base (time-stamp counter)'
    LINE s_l_clock
.tmp:
    call temp_lines
    cmp byte [has_rapl], 0
    je .cores
    cmp dword [watts10], 0
    je .cores
    call sb_reset
    mov eax, [watts10]
    call sb_dec1
    SB ' W (package)'
    mov eax, [watts10]
    imul eax, eax, 100          ; of 100 W
    xor edx, edx
    mov ecx, 100
    div ecx
    cmp eax, 1000
    jbe .pw
    mov eax, 1000
.pw:
    METER s_l_power
.cores:
    call sb_reset
    SB 'Programs run on core 0'
    mov eax, [cpus]
    cmp eax, 1
    jbe .c1
    SB '; the other '
    mov eax, [cpus]
    dec eax
    call sb_dec
    SB ' are idle now (qwen.bin puts them all to work)'
.c1:
    SB '. Busy is the share of time core 0 is not resting.'
    call note_line

    ; ---- fans ----
    lea rsi, [s_h_fans]
    call heading
    call fan_lines

    ; ---- memory ----
    lea rsi, [s_h_mem]
    call heading
    call mem_line

    ; ---- network ----
    lea rsi, [s_h_net]
    call heading
    call net_lines

    ; ---- battery ----
    lea rsi, [s_h_bat]
    call heading
    call bat_lines

    ; ---- USB ----
    lea rsi, [s_h_usb]
    call heading
    call usb_lines
    ret

; CPU (and GPU) temperatures
temp_lines:
    cmp byte [has_dts], 0
    je .ec
    call sb_reset
    mov eax, [temp]
    call sb_dec
    SB ' C (limit '
    mov eax, [tjmax]
    call sb_dec
    SB ' C)'
    mov eax, [temp]
    imul eax, eax, 1000
    xor edx, edx
    mov ecx, [tjmax]
    div ecx
    METER s_l_temp
    jmp .gpu
.ec:
    cmp byte [fan_ok], 0
    je .none
    call sb_reset
    mov eax, [ec_tcpu]
    call sb_dec
    SB ' C (embedded controller)'
    mov eax, [ec_tcpu]
    imul eax, eax, 10
    cmp eax, 1000
    jbe .e1
    mov eax, 1000
.e1:
    METER s_l_temp
.gpu:
    cmp byte [fan_ok], 0
    je .r
    cmp dword [ec_tgpu], 0
    je .r
    call sb_reset
    mov eax, [ec_tgpu]
    call sb_dec
    SB ' C'
    mov eax, [ec_tgpu]
    imul eax, eax, 10
    cmp eax, 1000
    jbe .e2
    mov eax, 1000
.e2:
    METER s_l_gtemp
.r:
    ret
.none:
    call sb_reset
    SB 'no sensor this program can read'
    LINE s_l_temp
    ret

fan_lines:
    cmp byte [fan_ok], 0
    je .none
    call sb_reset
    mov eax, [rpm_cpu]
    call sb_dec
    SB ' RPM'
    call fan_mode_text
    mov eax, [rpm_cpu]
    call rpm_bar
    METER s_l_fcpu
    call sb_reset
    mov eax, [rpm_gpu]
    call sb_dec
    SB ' RPM'
    mov eax, [rpm_gpu]
    call rpm_bar
    METER s_l_fgpu
    ret
.none:
    call sb_reset
    SB 'Fan speeds are read from the embedded controller of the Acer Nitro '
    SB 'AN515-46, -54, -56, -57, -58 and AN517-55. '
    cmp byte [sys_product], 0
    je .nn
    SB 'This computer reports itself as '
    lea rsi, [sys_vendor]
    call sb_str
    mov al, ' '
    call sb_ch
    lea rsi, [sys_product]
    call sb_str
    SB ', whose fan registers are not known.'
    jmp .w
.nn:
    SB 'This computer does not say what model it is.'
.w:
    jmp note_line

; EAX = RPM -> EAX = 0..1000 of 6000 RPM
rpm_bar:
    imul eax, eax, 1000
    xor edx, edx
    mov ecx, 6000
    div ecx
    cmp eax, 1000
    jbe .r
    mov eax, 1000
.r:
    ret

; ", auto" etc. from EC register 0x22
fan_mode_text:
    mov eax, [fan_mode]
    and eax, 0x0C
    cmp eax, 0x04
    je .a
    cmp eax, 0x0C
    je .m
    cmp eax, 0x08
    je .f
    ret
.a:
    SB ', firmware control'
    ret
.m:
    SB ', set by a program'
    ret
.f:
    SB ', full speed'
    ret

mem_line:
    call sb_reset
    mov rax, [ram]
    test rax, rax
    jz .none
    mov rax, [ram]
    sub rax, [ram_free]
    call sb_bytes
    SB ' in use of '
    mov rax, [ram]
    call sb_bytes
    SB ' ('
    mov rax, [ram_free]
    call sb_bytes
    SB ' free)'
    mov rax, [ram]
    sub rax, [ram_free]
    imul rax, rax, 1000
    xor edx, edx
    div qword [ram]
    METER s_l_mem
    ret
.none:
    SB 'the memory map could not be read'
    LINE s_l_mem
    ret

; =============================================================================
;  Hardware page
page_hw:
    lea rsi, [s_h_comp]
    call heading
    call sb_reset
    cmp byte [sys_product], 0
    je .nm
    lea rsi, [sys_vendor]
    call sb_str
    mov al, ' '
    call sb_ch
    lea rsi, [sys_product]
    call sb_str
    jmp .m
.nm:
    SB 'not given (no SMBIOS system entry)'
.m:
    LINE s_l_model
    call sb_reset
    cmp byte [bios_vendor], 0
    je .nb
    lea rsi, [bios_vendor]
    call sb_str
    SB ', version '
    lea rsi, [bios_ver]
    call sb_str
    cmp byte [bios_date], 0
    je .bd
    SB ' of '
    lea rsi, [bios_date]
    call sb_str
.bd:
    LINE s_l_bios
.nb:
    call sb_reset
    lea rsi, [fw_vendor]
    call sb_str
    SB ', revision 0x'
    mov eax, [fw_rev]
    shr eax, 16
    call sb_hex4
    mov eax, [fw_rev]
    call sb_hex4
    SB ', UEFI '
    mov eax, [uefi_rev]
    shr eax, 16
    call sb_dec
    mov al, '.'
    call sb_ch
    movzx eax, word [uefi_rev]
    xor edx, edx
    mov ecx, 10
    div ecx
    call sb_dec
    test edx, edx
    jz .u
    mov al, '.'
    call sb_ch
    mov eax, edx
    call sb_dec
.u:
    LINE s_l_uefi

    lea rsi, [s_h_cpu]
    call heading
    call sb_reset
    lea rsi, [brand]
    cmp byte [rsi], 0
    jne .br
    lea rsi, [cpu_vendor]
.br:
    call sb_str
    LINE s_l_cpu
    call sb_reset
    mov eax, [cpus]
    call sb_dec
    SB ' logical processors'
    cmp dword [cpus_all], 0
    je .ca
    mov eax, [cpus_all]
    cmp eax, [cpus]
    je .ca
    SB ' enabled of '
    mov eax, [cpus_all]
    call sb_dec
.ca:
    LINE s_l_cores
    call sb_reset
    mov rax, [hz]
    xor edx, edx
    mov ecx, 10000000
    div rcx
    call sb_dec2
    SB ' GHz time-stamp counter'
    cmp dword [mhz_max], 0
    je .mx
    SB ', up to '
    mov eax, [mhz_max]
    xor edx, edx
    mov ecx, 10
    div ecx
    call sb_dec2
    SB ' GHz'
.mx:
    LINE s_l_clock
    call sb_reset
    lea rsi, [s_f_none]
    mov eax, [cpu1c]
    bt eax, 28
    jnc .f1
    SB 'AVX '
.f1:
    bt dword [cpu7b], 5
    jnc .f2
    SB 'AVX2 '
.f2:
    bt dword [cpu1c], 12
    jnc .f3
    SB 'FMA '
.f3:
    bt dword [cpu7b], 16
    jnc .f4
    SB 'AVX-512 '
.f4:
    bt dword [cpu1c], 5
    jnc .f5
    SB 'VT-x '
.f5:
    bt dword [cpu1c], 25
    jnc .f6
    SB 'AES '
.f6:
    LINE s_l_feat

    lea rsi, [s_h_mem]
    call heading
    call sb_reset
    mov rax, [ram]
    call sb_bytes
    SB ' usable (firmware memory map)'
    LINE s_l_ram
    call mem_line

    lea rsi, [s_h_screen]
    call heading
    call sb_reset
    mov eax, [scr_w]
    call sb_dec
    SB ' x '
    mov eax, [scr_h]
    call sb_dec
    SB ' pixels'
    LINE s_l_res

    lea rsi, [s_h_temps]
    call heading
    call temp_lines
    lea rsi, [s_h_fans]
    call heading
    call fan_lines

    lea rsi, [s_h_more]
    call heading
    call sb_reset
    SB 'PCI devices, drives, partitions and file systems: run hwinfo '
    SB '(run /programs/hwinfo.bin). It also saves a full report to the stick.'
    call note_line
    ret

; =============================================================================
;  sensors
cpu_init:
    xor eax, eax
    cpuid
    mov [cpu_vendor], ebx
    mov [cpu_vendor + 4], edx
    mov [cpu_vendor + 8], ecx
    mov ebx, eax                ; highest leaf
    mov [max_leaf], eax
    mov eax, 1
    cpuid
    mov [cpu1c], ecx
    mov [cpu1a], eax
    cmp dword [max_leaf], 7
    jb .b
    mov eax, 7
    xor ecx, ecx
    cpuid
    mov [cpu7b], ebx
.b:
    ; brand string
    mov eax, 0x80000000
    cpuid
    cmp eax, 0x80000004
    jb .nobrand
    lea rdi, [brandraw]
    mov esi, 0x80000002
.bl:
    mov eax, esi
    cpuid
    mov [rdi], eax
    mov [rdi + 4], ebx
    mov [rdi + 8], ecx
    mov [rdi + 12], edx
    add rdi, 16
    inc esi
    cmp esi, 0x80000004
    jbe .bl
    mov byte [rdi], 0
    lea rsi, [brandraw]         ; without the leading spaces
.sk:
    cmp byte [rsi], ' '
    jne .cp
    inc rsi
    jmp .sk
.cp:
    lea rdi, [brand]
    mov ecx, 48
    rep movsb
.nobrand:
    ; base / max frequency, if the processor gives them (leaf 0x16, MHz)
    cmp dword [max_leaf], 0x16
    jb .nf16
    mov eax, 0x16
    cpuid
    and ebx, 0xFFFF
    mov [mhz_max], ebx
.nf16:
    cmp dword [max_leaf], 6
    jb .r
    mov eax, 6
    cpuid
    test ecx, 1                 ; APERF / MPERF (Intel and AMD)
    jz .na
    mov byte [has_aperf], 1
.na:
    cmp dword [cpu_vendor], 'Genu'
    jne .r
    cmp dword [cpu_vendor + 8], 'ntel'
    jne .r
    mov ebx, eax
    mov eax, [cpu1a]            ; family 6 model
    mov ecx, eax
    shr ecx, 8
    and ecx, 0xF
    cmp ecx, 6
    jne .r
    mov edx, eax
    shr edx, 4
    and edx, 0xF
    shr eax, 12
    and eax, 0xF0
    or edx, eax
    mov [model], edx
    test ebx, 1                 ; digital thermal sensor
    jz .rapl
    mov byte [has_dts], 1
    test ebx, 1 << 6
    jz .tj
    mov byte [has_ptm], 1
.tj:
    mov dword [tjmax], 100
    cmp dword [model], 0x1A
    jb .rapl
    mov ecx, 0x1A2
    rdmsr
    shr eax, 16
    and eax, 0xFF
    cmp eax, 50
    jb .rapl
    mov [tjmax], eax
.rapl:
    lea rsi, [rapl_models]
.rm:
    movzx eax, byte [rsi]
    test eax, eax
    jz .r
    inc rsi
    cmp eax, [model]
    jne .rm
    mov byte [has_rapl], 1
    mov ecx, 0x606
    rdmsr
    shr eax, 8
    and eax, 0x1F
    mov [eunit], eax
.r:
    ret

; Every second: processor, memory, fans
sample:
    push rbx
    push r12
    call now
    mov r12, rax
    mov rbx, rax
    sub rbx, [samp_t]           ; ticks since the last sample
    mov [samp_t], r12
    cmp byte [has_dts], 0
    je .nt
    mov ecx, 0x19C
    cmp byte [has_ptm], 0
    je .th
    mov ecx, 0x1B1
.th:
    rdmsr
    shr eax, 16
    and eax, 0x7F
    mov ecx, [tjmax]
    sub ecx, eax
    mov [temp], ecx
.nt:
    cmp byte [has_aperf], 0
    je .nf
    mov ecx, 0xE7               ; MPERF
    rdmsr
    shl rdx, 32
    or rax, rdx
    mov r8, rax
    mov ecx, 0xE8               ; APERF
    rdmsr
    shl rdx, 32
    or rax, rdx
    mov r9, rax
    mov rcx, r8
    sub rcx, [mperf]
    mov rax, r9
    sub rax, [aperf]
    mov [mperf], r8
    mov [aperf], r9
    test rcx, rcx
    jz .nf
    test rbx, rbx
    jz .nf
    push rcx
    xor edx, edx                ; MHz*10 = TSC rate * dAPERF / dMPERF / 100000
    mul qword [hz]
    div rcx
    xor edx, edx
    mov ecx, 100000
    div rcx
    mov [mhz], eax
    pop rax                     ; busy*10 = dMPERF * 1000 / dTSC
    imul rax, rax, 1000
    xor edx, edx
    div rbx
    cmp eax, 1000
    jbe .bz
    mov eax, 1000
.bz:
    mov [busy10], eax
    mov eax, [mhz]              ; the fastest clock seen
    cmp eax, [mhz_seen]
    jbe .nf
    mov [mhz_seen], eax
.nf:
    cmp byte [has_rapl], 0
    je .np
    mov ecx, 0x611
    rdmsr
    mov ecx, eax
    sub ecx, [energy]
    mov [energy], eax
    test rbx, rbx
    jz .np
    mov eax, ecx                ; W*10 = dE / 2^unit * 10 * hz / ticks
    imul rax, rax, 10
    mul qword [hz]
    div rbx
    mov ecx, [eunit]
    shr rax, cl
    cmp eax, 5000
    ja .np
    mov [watts10], eax
.np:
    call meminfo
    call fan_read
    mov byte [have_sample], 1
    pop r12
    pop rbx
    ret

; Total memory and what is free, from the UEFI memory map
meminfo:
    push rbx
    push r12
    mov rdx, [scratch]
    test rdx, rdx
    jz .r
    mov qword [mm_size], 0x10000
    lea rcx, [mm_size]
    lea r8, [mm_key]
    lea r9, [mm_dsize]
    lea r10, [mm_dver]
    mov rax, [bs]
    mov rax, [rax + 56]         ; GetMemoryMap
    call efi
    test rax, rax
    jnz .r
    mov rsi, [scratch]
    mov rcx, [mm_size]
    add rcx, rsi
    xor ebx, ebx
    xor r12d, r12d
.l:
    cmp rsi, rcx
    jae .d
    mov eax, [rsi]
    mov rdx, [rsi + 24]
    shl rdx, 12
    cmp eax, 7                  ; conventional: free
    jne .nfree
    add r12, rdx
    add rbx, rdx
    jmp .n
.nfree:
    cmp eax, 1
    jb .n
    cmp eax, 6                  ; loader, boot and runtime services
    ja .n
    add rbx, rdx
.n:
    add rsi, [mm_dsize]
    jmp .l
.d:
    mov [ram], rbx
    mov [ram_free], r12
.r:
    pop r12
    pop rbx
    ret

; logical processors from the firmware's MP services
mp_count:
    mov dword [cpus], 1
    lea rcx, [guid_mp]
    xor edx, edx
    lea r8, [tmpq]
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_PROT]
    call efi
    test rax, rax
    jnz .r
    mov rcx, [tmpq]
    lea rdx, [tmpq2]            ; all
    lea r8, [tmpq3]             ; enabled
    mov rax, [rcx]              ; GetNumberOfProcessors
    call efi
    test rax, rax
    jnz .r
    mov eax, [tmpq3]
    test eax, eax
    jz .r
    mov [cpus], eax
    mov eax, [tmpq2]
    mov [cpus_all], eax
.r:
    ret

; =============================================================================
;  SMBIOS
smb_init:
    mov rax, [st]
    mov rcx, [rax + 104]        ; configuration tables: count, address
    mov rbx, [rax + 112]
    lea rsi, [guid_smbios3]
    call find_cfg
    jnc .v3
    lea rsi, [guid_smbios]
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
    mov [smb_start], rdx
    add rdx, rcx
    mov [smb_end], rdx
.r:
    ret

; RCX = tables, RBX = array, RSI = GUID -> RAX = table, CF=1 if none
find_cfg:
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
    clc
    ret
.n:
    add rbx, 24
    dec rcx
    jmp .l
.nf:
    stc
    ret

; EAX = structure type -> RBX = the first one, CF=1 if none
smb_find:
    push rsi
    push rcx
    push r12
    mov edi, eax
    mov rbx, [smb_start]
    mov r12, [smb_end]
    test rbx, rbx
    jz .nf
.l:
    lea rax, [rbx + 4]
    cmp rax, r12
    ja .nf
    movzx ecx, byte [rbx + 1]
    cmp ecx, 4
    jb .nf
    movzx eax, byte [rbx]
    cmp eax, 127
    je .nf
    cmp eax, edi
    je .yes
    lea rsi, [rbx + rcx]
.z:
    lea rax, [rsi + 1]
    cmp rax, r12
    jae .nf
    cmp word [rsi], 0
    je .zn
    inc rsi
    jmp .z
.zn:
    lea rbx, [rsi + 2]
    jmp .l
.yes:
    clc
    jmp .r
.nf:
    stc
.r:
    pop r12
    pop rcx
    pop rsi
    ret

; RBX = structure, EAX = string number, RDI = 64-byte buffer
smb_str:
    push rsi
    push rcx
    mov byte [rdi], 0
    mov [smb_s0], rdi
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
    cmp byte [rsi], 0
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
    lea rcx, [rdi - 1]          ; drop trailing spaces
.t:
    cmp rcx, [smb_s0]
    jb .r
    cmp byte [rcx], ' '
    jne .r
    mov byte [rcx], 0
    dec rcx
    jmp .t
.r:
    pop rcx
    pop rsi
    ret

system_info:
    push rbx
    mov eax, 1                  ; system
    call smb_find
    jc .b
    movzx eax, byte [rbx + 4]
    lea rdi, [sys_vendor]
    call smb_str
    movzx eax, byte [rbx + 5]
    lea rdi, [sys_product]
    call smb_str
.b:
    xor eax, eax                ; firmware
    call smb_find
    jc .bat
    movzx eax, byte [rbx + 4]
    lea rdi, [bios_vendor]
    call smb_str
    movzx eax, byte [rbx + 5]
    lea rdi, [bios_ver]
    call smb_str
    movzx eax, byte [rbx + 8]
    lea rdi, [bios_date]
    call smb_str
.bat:
    mov eax, 22                 ; portable battery
    call smb_find
    jc .fw
    mov byte [bat_ok], 1
    movzx eax, byte [rbx + 8]   ; device name
    lea rdi, [bat_name]
    call smb_str
    movzx eax, byte [rbx + 5]   ; manufacturer
    lea rdi, [bat_maker]
    call smb_str
    movzx eax, byte [rbx + 9]
    mov [bat_chem], eax
    movzx eax, word [rbx + 10]  ; design capacity, mWh
    movzx ecx, byte [rbx + 1]
    cmp ecx, 0x16
    jb .nm
    movzx ecx, byte [rbx + 0x15]
    test ecx, ecx
    jz .nm
    imul eax, ecx
.nm:
    mov [bat_mwh], eax
    movzx eax, word [rbx + 12]
    mov [bat_mv], eax
.fw:
    mov rax, [st]               ; UEFI firmware vendor and revisions
    mov ecx, [rax + 8]
    mov [uefi_rev], ecx
    mov ecx, [rax + 32]
    mov [fw_rev], ecx
    mov rsi, [rax + 24]
    lea rdi, [fw_vendor]
    mov ecx, 60
    call w2a
    pop rbx
    ret

bat_lines:
    cmp byte [bat_ok], 0
    je .none
    call sb_reset
    lea rsi, [bat_maker]
    cmp byte [rsi], 0
    je .m
    call sb_str
    mov al, ' '
    call sb_ch
.m:
    lea rsi, [bat_name]
    call sb_str
    mov eax, [bat_chem]
    cmp eax, 6
    je .li
    cmp eax, 8
    je .lp
    jmp .cap
.li:
    SB ', lithium-ion'
    jmp .cap
.lp:
    SB ', lithium polymer'
.cap:
    cmp dword [bat_mwh], 0
    je .v
    SB ', designed for '
    mov eax, [bat_mwh]
    xor edx, edx
    mov ecx, 100
    div ecx
    call sb_dec1
    SB ' Wh'
.v:
    cmp dword [bat_mv], 0
    je .l
    SB ' at '
    mov eax, [bat_mv]
    xor edx, edx
    mov ecx, 100
    div ecx
    call sb_dec1
    SB ' V'
.l:
    LINE s_l_bat
    call sb_reset
    SB 'Charge level, power draw and whether it is plugged in come from ACPI '
    SB 'methods that AsmOS cannot run yet, so they are not shown.'
    jmp note_line
.none:
    call sb_reset
    SB 'No battery is listed by the firmware (SMBIOS). On a laptop, charge level '
    SB 'and power draw need ACPI, which AsmOS cannot run yet.'
    jmp note_line

; =============================================================================
;  fans (Acer Nitro embedded controller, read only)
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
    mov al, 0x80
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

; CL = low register -> EAX = 16-bit value, or 0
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

fan_init:
    push rbx
    lea rsi, [sys_vendor]
    lea rdi, [w_acer]
    call contains_ci
    jne .r
    lea rbx, [fan_models]
.m:
    cmp byte [rbx], 0
    je .r
    lea rsi, [sys_product]
    mov rdi, rbx
    call contains_ci
    je .known
.skip:
    inc rbx
    cmp byte [rbx - 1], 0
    jne .skip
    jmp .m
.known:
    mov cl, 0x22
    call ec_read
    jc .r
    mov byte [fan_ok], 1
.r:
    pop rbx
    ret

fan_read:
    cmp byte [fan_ok], 0
    je .r
    mov cl, 0x13
    call ec_read16
    mov [rpm_cpu], eax
    mov cl, 0x15
    call ec_read16
    mov [rpm_gpu], eax
    mov cl, 0xB0
    call ec_read
    jc .r
    movzx eax, al
    mov [ec_tcpu], eax
    mov cl, 0xB6
    call ec_read
    jc .r
    movzx eax, al
    mov [ec_tgpu], eax
    mov cl, 0x22
    call ec_read
    jc .r
    movzx eax, al
    mov [fan_mode], eax
.r:
    ret

; =============================================================================
;  network: the firmware's Simple Network Protocol adapters
net_scan:
    push rbx
    push r12
    push r13
    mov ecx, 2                  ; ByProtocol
    lea rdx, [guid_snp]
    xor r8d, r8d
    lea r9, [tmpq]              ; count
    lea r10, [tmpq2]            ; buffer
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi
    test rax, rax
    jz .have
    mov dword [net_n], 0
    jmp .r
.have:
    mov r12, [tmpq2]
    mov r13, [tmpq]
    cmp r13, MAX_NET
    jbe .n
    mov r13d, MAX_NET
.n:
    mov [net_n], r13d
    xor ebx, ebx
.l:
    cmp ebx, r13d
    jae .free
    mov rcx, [r12 + rbx * 8]
    lea rdx, [guid_snp]
    lea r8, [tmpq3]
    mov qword [tmpq3], 0
    mov rax, [bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi
    lea rdi, [net_tab]
    imul eax, ebx, 64
    add rdi, rax                ; +0 snp, +8 rx bytes, +16 tx bytes,
    mov rax, [tmpq3]            ; +24 rx rate, +32 tx rate, +40 stats ok
    cmp rax, [rdi]
    je .same
    mov [rdi], rax              ; a different adapter here: start again
    mov qword [rdi + 8], 0
    mov qword [rdi + 16], 0
    mov qword [rdi + 24], 0
    mov qword [rdi + 32], 0
    mov byte [rdi + 41], 0
.same:
    mov byte [rdi + 40], 0
    mov rcx, [rdi]
    test rcx, rcx
    jz .nx
    mov rax, [rcx + 120]        ; Mode
    test rax, rax
    jz .nx
    cmp dword [rax], 2          ; initialized: the counters can be read
    jne .nx
    push rdi
    mov qword [tmpq], 256
    xor edx, edx                ; do not reset
    lea r8, [tmpq]
    lea r9, [netstats]
    mov rax, [rcx + 64]         ; Statistics
    call efi
    pop rdi
    test rax, rax
    jnz .nx
    cmp qword [tmpq], 160       ; it must reach TxTotalBytes
    jb .nx
    mov byte [rdi + 40], 1
    cmp byte [rdi + 41], 2      ; readings so far (the first gives no rate)
    jae .cnt
    inc byte [rdi + 41]
.cnt:
    mov rax, [netstats + 72]    ; RxTotalBytes
    mov rcx, rax
    sub rcx, [rdi + 8]
    mov [rdi + 8], rax
    shr rcx, 1                  ; per second (scanned every 2 s)
    mov [rdi + 24], rcx
    mov rax, [netstats + 152]   ; TxTotalBytes
    mov rcx, rax
    sub rcx, [rdi + 16]
    mov [rdi + 16], rax
    shr rcx, 1
    mov [rdi + 32], rcx
.nx:
    inc ebx
    jmp .l
.free:
    mov rcx, r12
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi
.r:
    pop r13
    pop r12
    pop rbx
    ret

net_lines:
    push rbx
    push r14
    cmp dword [net_n], 0
    jne .have
    call sb_reset
    SB 'No network adapter driver is loaded by the firmware, so there is no '
    SB "activity to show. (wifi.bin has AsmOS's own Wi-Fi driver.)"
    call note_line
    jmp .r
.have:
    xor ebx, ebx
.l:
    cmp ebx, [net_n]
    jae .r
    lea r14, [net_tab]
    imul eax, ebx, 64
    add r14, rax
    call net_dup
    je .nx
    call sb_reset
    mov rcx, [r14]
    test rcx, rcx
    jz .nx
    mov rcx, [rcx + 120]
    test rcx, rcx
    jz .nx
    mov edx, [rcx + 4]          ; MAC (HwAddressSize bytes of CurrentAddress)
    cmp edx, 6
    ja .six
    test edx, edx
    jnz .mac
.six:
    mov edx, 6
.mac:
    xor esi, esi
.ml:
    mov al, [rcx + 552 + rsi]
    call sb_hex2
    inc esi
    cmp esi, edx
    jae .md
    mov al, ':'
    call sb_ch
    jmp .ml
.md:
    mov eax, [rcx]
    cmp eax, 2
    je .st2
    cmp eax, 1
    je .st1
    SB ', not started (idle)'
    jmp .cab
.st1:
    SB ', started'
    jmp .cab
.st2:
    SB ', running'
.cab:
    cmp byte [rcx + 651], 0     ; MediaPresentSupported
    je .act
    cmp byte [rcx + 652], 0
    je .nocab
    SB ', link up'
    jmp .act
.nocab:
    SB ', no link'
.act:
    cmp byte [r14 + 40], 0
    je .nostat
    cmp byte [r14 + 41], 2
    jb .wait
    SB ', in '
    mov rax, [r14 + 24]
    call sb_rate
    SB ', out '
    mov rax, [r14 + 32]
    call sb_rate
    mov rax, [r14 + 24]         ; bar: of 1 MB/s
    add rax, [r14 + 32]
    imul rax, rax, 1000
    shr rax, 20
    cmp rax, 1000
    jbe .bar
    mov eax, 1000
.bar:
    lea rsi, [s_l_adapter]
    mov [lbl], rsi
    call meter_line
    jmp .nx
.wait:
    SB ', measuring...'
    jmp .line
.nostat:
    mov rcx, [r14]
    mov rcx, [rcx + 120]
    cmp dword [rcx], 2
    jne .line
    SB ', no traffic counters'
.line:
    LINE s_l_adapter
.nx:
    inc ebx
    jmp .l
.r:
    pop r14
    pop rbx
    ret

; R14 = adapter EBX's entry -> ZF=1 if an earlier adapter has the same
; address (the firmware gives one card several handles)
net_dup:
    push rcx
    push rdx
    push rsi
    push rdi
    mov rsi, [r14]
    test rsi, rsi
    jz .no
    mov rsi, [rsi + 120]
    test rsi, rsi
    jz .no
    xor ecx, ecx
.l:
    cmp ecx, ebx
    jae .no
    imul eax, ecx, 64
    lea rdi, [net_tab]
    mov rdi, [rdi + rax]
    test rdi, rdi
    jz .n
    mov rdi, [rdi + 120]
    test rdi, rdi
    jz .n
    mov eax, [rsi + 552]
    cmp eax, [rdi + 552]
    jne .n
    mov ax, [rsi + 556]
    cmp ax, [rdi + 556]
    jne .n
    ; the same card: keep the one whose counters work, shown first
    xor eax, eax
    jmp .r
.n:
    inc ecx
    jmp .l
.no:
    or eax, 1
.r:
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    ret

; =============================================================================
;  USB: the firmware's USB I/O handles (one per device function)
usb_scan:
    push rbx
    push r12
    push r13
    push r14
    lea rdi, [usb_tab]          ; nothing seen yet this time
    xor ecx, ecx
.clr:
    cmp ecx, [usb_n]
    jae .cd
    mov byte [rdi + 13], 0
    add rdi, USB_ENT
    inc ecx
    jmp .clr
.cd:
    mov ecx, 2
    lea rdx, [guid_usbio]
    xor r8d, r8d
    lea r9, [tmpq]
    lea r10, [tmpq2]
    mov rax, [bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi
    test rax, rax
    jnz .gone
    mov r12, [tmpq2]
    mov r13, [tmpq]
    xor r14d, r14d
.l:
    cmp r14, r13
    jae .free
    mov rbx, [r12 + r14 * 8]
    call usb_find               ; RDI = its entry, CF=1 if new
    jnc .seen
    call usb_add
    jc .nx
.seen:
    mov byte [rdi + 13], 1
.nx:
    inc r14
    jmp .l
.free:
    mov rcx, r12
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi
.gone:
    ; entries not seen any more: unplugged
    xor ecx, ecx
    lea rdi, [usb_tab]
.g:
    cmp ecx, [usb_n]
    jae .r
    cmp byte [rdi + 13], 0
    jne .gn
    inc dword [usb_removed]
    lea rsi, [rdi + 24]         ; remember its name for the event line
    push rdi
    push rcx
    lea rdi, [usb_last_gone]
    mov ecx, 40
    rep movsb
    pop rcx
    pop rdi
    call now
    mov [usb_gone_t], rax
    push rcx                    ; remove: move the last entry here
    mov eax, [usb_n]
    dec eax
    mov [usb_n], eax
    imul eax, eax, USB_ENT
    lea rsi, [usb_tab]
    add rsi, rax
    push rdi
    mov ecx, USB_ENT
    rep movsb
    pop rdi
    pop rcx
    jmp .g
.gn:
    add rdi, USB_ENT
    inc ecx
    jmp .g
.r:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; RBX = handle -> RDI = entry, CF=1 if not in the table
usb_find:
    lea rdi, [usb_tab]
    xor ecx, ecx
.l:
    cmp ecx, [usb_n]
    jae .no
    cmp [rdi], rbx
    je .yes
    add rdi, USB_ENT
    inc ecx
    jmp .l
.yes:
    clc
    ret
.no:
    stc
    ret

; RBX = handle: read its descriptors into a new entry -> RDI, CF=1 if not
usb_add:
    push r12
    mov eax, [usb_n]
    cmp eax, MAX_USB
    jae .fail
    imul eax, eax, USB_ENT
    lea r12, [usb_tab]
    add r12, rax
    mov rcx, rbx
    lea rdx, [guid_usbio]
    lea r8, [tmpq3]
    mov rax, [bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi
    test rax, rax
    jnz .fail
    mov rdi, r12
    mov ecx, USB_ENT / 8
    xor eax, eax
    rep stosq
    mov [r12], rbx
    mov rcx, [tmpq3]
    lea rdx, [usbdesc]
    mov rax, [rcx + 48]         ; UsbGetDeviceDescriptor
    call efi
    test rax, rax
    jnz .fail
    mov ax, [usbdesc + 8]
    mov [r12 + 8], ax
    mov ax, [usbdesc + 10]
    mov [r12 + 10], ax
    mov al, [usbdesc + 4]       ; device class
    mov [r12 + 12], al
    mov rcx, [tmpq3]
    lea rdx, [usbif]
    mov rax, [rcx + 64]         ; UsbGetInterfaceDescriptor
    call efi
    test rax, rax
    jnz .noif
    mov al, [usbif + 5]         ; interface class
    mov [r12 + 12], al
    mov al, [usbif + 7]         ; protocol (1 keyboard, 2 mouse)
    mov [r12 + 14], al
.noif:
    ; the product name, if the device has one
    movzx r8d, byte [usbdesc + 15]
    test r8d, r8d
    jz .nn
    mov rcx, [tmpq3]
    mov edx, 0x409              ; English
    lea r9, [tmpq]
    mov qword [tmpq], 0
    mov rax, [rcx + 80]         ; UsbGetStringDescriptor
    call efi
    test rax, rax
    jnz .nn
    mov rsi, [tmpq]
    lea rdi, [r12 + 24]
    mov ecx, 40
    call w2a
    mov rcx, [tmpq]
    mov rax, [bs]
    mov rax, [rax + BS_FREE_POOL]
    call efi
.nn:
    cmp byte [usb_first], 0
    jne .old
    call now                    ; plugged in while watching: mark it
    mov rcx, [hz]
    imul rcx, rcx, NEW_SECS
    add rax, rcx
    mov [r12 + 16], rax
    inc dword [usb_added]
.old:
    inc dword [usb_n]
    mov rdi, r12
    pop r12
    clc
    ret
.fail:
    pop r12
    stc
    ret

usb_lines:
    push rbx
    push r14
    call sb_reset
    mov eax, [usb_n]
    call sb_dec
    SB ' device functions connected (keyboards, mice, drives, hubs...)'
    cmp dword [usb_added], 0
    jne .ev
    cmp dword [usb_removed], 0
    je .hd
.ev:
    SB '; since SysMon started: '
    mov eax, [usb_added]
    call sb_dec
    SB ' plugged in, '
    mov eax, [usb_removed]
    call sb_dec
    SB ' removed'
.hd:
    LINE s_l_usb
    ; a recent removal
    cmp qword [usb_gone_t], 0
    je .list
    call now
    sub rax, [usb_gone_t]
    mov rcx, [hz]
    imul rcx, rcx, NEW_SECS
    cmp rax, rcx
    ja .list
    call sb_reset
    SB 'removed: '
    lea rsi, [usb_last_gone]
    cmp byte [rsi], 0
    jne .gn
    lea rsi, [s_unnamed]
.gn:
    call sb_str
    call room
    jc .r
    lea edi, [r13d + LABEL_W]
    mov esi, r12d
    mov r8d, [colors + 12]
    call txt_sb
    add r12d, LINE_H
.list:
    xor ebx, ebx
.l:
    cmp ebx, [usb_n]
    jae .r
    call room
    jc .r
    lea r14, [usb_tab]
    imul eax, ebx, USB_ENT
    add r14, rax
    call sb_reset
    movzx eax, byte [r14 + 12]
    movzx ecx, byte [r14 + 14]
    call usb_class
    call sb_str
    SB '  '
    mov ax, [r14 + 8]
    call sb_hex4
    mov al, ':'
    call sb_ch
    mov ax, [r14 + 10]
    call sb_hex4
    cmp byte [r14 + 24], 0
    je .nn
    SB '  '
    lea rsi, [r14 + 24]
    call sb_str
.nn:
    mov r8d, [colors]
    mov rax, [r14 + 16]         ; newly plugged in: highlighted
    test rax, rax
    jz .d
    call now
    cmp rax, [r14 + 16]
    ja .d
    SB '  (new)'
    mov r8d, [colors + 12]
.d:
    lea edi, [r13d + LABEL_W]
    mov esi, r12d
    call txt_sb
    add r12d, LINE_H - 2
    inc ebx
    jmp .l
.r:
    pop r14
    pop rbx
    ret

; EAX = class, ECX = protocol -> RSI = name
usb_class:
    lea rsi, [s_uc_other]
    cmp eax, 3
    jne .n3
    lea rsi, [s_uc_hid]
    cmp ecx, 1
    jne .m
    lea rsi, [s_uc_kbd]
.m:
    cmp ecx, 2
    jne .r
    lea rsi, [s_uc_mouse]
    ret
.n3:
    lea rdx, [usb_classes]
.l:
    movzx edi, byte [rdx]
    cmp edi, 0xFF
    je .r
    cmp edi, eax
    je .y
    inc rdx
.s:
    inc rdx
    cmp byte [rdx - 1], 0
    jne .s
    jmp .l
.y:
    lea rsi, [rdx + 1]
.r:
    ret

; =============================================================================
;  data
guid_mp:      GUID 0x3fdda605, 0xa76e, 0x4f46, 0xad, 0x29, 0x12, 0xf4, 0x53, 0x1b, 0x3d, 0x08
guid_smbios3: GUID 0xf2fd1544, 0x9794, 0x4a2c, 0x99, 0x2e, 0xe5, 0xbb, 0xcf, 0x20, 0xe3, 0x94
guid_smbios:  GUID 0xeb9d2d31, 0x2d88, 0x11d3, 0x9a, 0x16, 0x00, 0x90, 0x27, 0x3f, 0xc1, 0x4d
guid_snp:     GUID 0xa19832b9, 0xac25, 0x11d3, 0x9a, 0x2d, 0x00, 0x90, 0x27, 0x3f, 0xc1, 0x4d
guid_usbio:   GUID 0x2b2f68d6, 0x0cd2, 0x44cf, 0x8e, 0x8b, 0xbb, 0xa2, 0x0b, 0x1b, 0x5b, 0x75

rapl_models db 0x2A, 0x2D, 0x3A, 0x3C, 0x3E, 0x3F, 0x45, 0x46, 0x47, 0x4E
            db 0x4F, 0x55, 0x56, 0x5E, 0x66, 0x6A, 0x6C, 0x7D, 0x7E, 0x8C
            db 0x8D, 0x8E, 0x8F, 0x97, 0x9A, 0x9E, 0xA5, 0xA6, 0xA7, 0xAA
            db 0xAC, 0xB7, 0xBA, 0xBF, 0xC5, 0xC6, 0
fan_models  db 'AN515-46', 0, 'AN515-54', 0, 'AN515-56', 0, 'AN515-57', 0
            db 'AN515-58', 0, 'AN517-55', 0, 0
w_acer      db 'acer', 0
w_hw        db 'hw', 0

usb_classes db 1, 'Audio', 0
            db 2, 'Communications', 0
            db 6, 'Camera (still image)', 0
            db 7, 'Printer', 0
            db 8, 'Storage', 0
            db 9, 'Hub', 0
            db 0x0A, 'Communications data', 0
            db 0x0B, 'Smart card', 0
            db 0x0E, 'Video / webcam', 0
            db 0xE0, 'Wireless / Bluetooth', 0
            db 0xEF, 'Composite', 0
            db 0xFF, 0
s_uc_other  db 'Device', 0
s_uc_hid    db 'Input device', 0
s_uc_kbd    db 'Keyboard', 0
s_uc_mouse  db 'Mouse', 0
s_unnamed   db 'a device', 0

s_mb_sysmon db 'SysMon', 0, 0
s_mb_hw     db 'Hardware', 0, 0
s_tb_sys    db 'F3:SYSMON', 0
s_tb_hw     db 'F4:HARDWARE', 0
s_tb_back   db 'ESC:TERMINAL', 0
s_t_sysmon  db 'System Monitor', 0
s_t_hw      db 'Hardware', 0
s_f_none    db 0

s_h_cpu     db 'PROCESSOR', 0
s_h_fans    db 'FANS', 0
s_h_mem     db 'MEMORY', 0
s_h_net     db 'NETWORK', 0
s_h_bat     db 'BATTERY', 0
s_h_usb     db 'USB', 0
s_h_comp    db 'COMPUTER', 0
s_h_screen  db 'SCREEN', 0
s_h_temps   db 'TEMPERATURES', 0
s_h_more    db 'MORE', 0

s_l_busy    db 'Core 0 busy', 0
s_l_clock   db 'Clock', 0
s_l_temp    db 'CPU temperature', 0
s_l_gtemp   db 'GPU temperature', 0
s_l_power   db 'Power', 0
s_l_fcpu    db 'CPU fan', 0
s_l_fgpu    db 'GPU fan', 0
s_l_mem     db 'In use', 0
s_l_adapter db 'Adapter', 0
s_l_bat     db 'Battery', 0
s_l_usb     db 'Connected', 0
s_l_model   db 'Model', 0
s_l_bios    db 'BIOS', 0
s_l_uefi    db 'UEFI firmware', 0
s_l_cpu     db 'Processor', 0
s_l_cores   db 'Cores', 0
s_l_feat    db 'Features', 0
s_l_ram     db 'Installed', 0
s_l_res     db 'Resolution', 0

align 8
args        dq 0
st          dq 0
bs          dq 0
rt          dq 0
efi_a7      dq 0
hz          dq 0
scratch     dq 0
last_t      dq 0
samp_t      dq 0
mperf       dq 0
aperf       dq 0
ram         dq 0
ram_free    dq 0
mm_size     dq 0
mm_key      dq 0
mm_dsize    dq 0
mm_dver     dq 0
tmpq        dq 0
tmpq2       dq 0
tmpq3       dq 0
smb_start   dq 0
smb_end     dq 0
sb_p        dq 0
lbl         dq 0
smb_s0      dq 0
usb_gone_t  dq 0
win         times 48 db 0
efitime     times 16 db 0
netstats    times 256 db 0
net_tab     times MAX_NET * 64 db 0
usbdesc     times 32 db 0
usbif       times 16 db 0
usb_tab     times MAX_USB * USB_ENT db 0
colors      times 64 db 0
page        dd 0
ticks       dd 0
scr_w       dd 0
scr_h       dd 0
mb_h        dd 19
max_leaf    dd 0
cpu1a       dd 0
cpu1c       dd 0
cpu7b       dd 0
model       dd 0
tjmax       dd 100
temp        dd 0
mhz         dd 0
mhz_max     dd 0
mhz_seen    dd 0
busy10      dd 0
eunit       dd 0
energy      dd 0
watts10     dd 0
cpus        dd 1
cpus_all    dd 0
uefi_rev    dd 0
fw_rev      dd 0
rpm_cpu     dd 0
rpm_gpu     dd 0
ec_tcpu     dd 0
ec_tgpu     dd 0
fan_mode    dd 0
bat_chem    dd 0
bat_mwh     dd 0
bat_mv      dd 0
net_n       dd 0
usb_n       dd 0
usb_added   dd 0
usb_removed dd 0
has_aperf   db 0
has_dts     db 0
has_ptm     db 0
has_rapl    db 0
have_sample db 0
fan_ok      db 0
bat_ok      db 0
usb_first   db 0
cpu_vendor  times 16 db 0
brandraw    times 52 db 0
brand       times 52 db 0
sys_vendor  times 64 db 0
sys_product times 64 db 0
bios_vendor times 64 db 0
bios_ver    times 64 db 0
bios_date   times 64 db 0
bat_name    times 64 db 0
bat_maker   times 64 db 0
fw_vendor   times 64 db 0
usb_last_gone times 40 db 0
clockbuf    times 16 db 0
sbuf        times 256 db 0
