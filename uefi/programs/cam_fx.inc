; =============================================================================
;  cam_fx.inc - extra live-video filters for cam.asm
;
;  cf_apply   rdi = source frame, rsi = destination frame (not the same),
;             edx = width, ecx = height, r8d = frame counter (animation),
;             r9d = effect (0 .. CF_FILTER_COUNT-1, others = plain copy)
;             Pixels are 0x00RRGGBB. Keeps rbx rbp r12-r15.
;  cf_name    r9d = effect -> rax = its name, zero-terminated
;
;  Position independent; its few variables live in the program image.
; =============================================================================

CF_FILTER_COUNT equ 10

cf_apply:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    cld
    mov [cf_fsrc], rdi
    mov [cf_fdst], rsi
    mov [cf_fw], edx
    mov [cf_fh], ecx
    mov [cf_fframe], r8d
    mov r9d, r9d
    cmp r9d, CF_FILTER_COUNT
    jb .ok
    xor r9d, r9d
.ok:
    lea rax, [cf_filter_jump]
    movsxd rdx, dword [rax + r9*4]
    add rax, rdx
    call rax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

cf_name:
    mov r9d, r9d
    cmp r9d, CF_FILTER_COUNT
    jb .ok
    xor r9d, r9d
.ok:
    lea rax, [cf_filter_names]
    movsxd rdx, dword [rax + r9*4]
    add rax, rdx
    ret

; --- eax = 0x00RRGGBB  ->  r11d = luma 0..255   (clobbers edx) ---
%macro CF_LUMA 0
    movzx r11d, al
    imul r11d, r11d, 29
    movzx edx, ah
    imul edx, edx, 150
    add r11d, edx
    mov edx, eax
    shr edx, 16
    movzx edx, dl
    imul edx, edx, 77
    add r11d, edx
    shr r11d, 8
%endmacro

; --- set rsi/rdi/ecx for a straight pixel loop ---
%macro CF_LINEAR 0
    mov rsi, [cf_fsrc]
    mov rdi, [cf_fdst]
    mov ecx, [cf_fw]
    imul ecx, [cf_fh]
%endmacro

; ===================== per-pixel colour filters ============================

cf_copy:
    CF_LINEAR
    rep movsd
    ret

cf_sepia:
    CF_LINEAR
    mov r8d, 255
.l: lodsd
    CF_LUMA
    lea eax, [r11 + 40]                 ; red
    cmp eax, r8d
    cmova eax, r8d
    shl eax, 16
    lea edx, [r11 + 15]                 ; green
    cmp edx, r8d
    cmova edx, r8d
    shl edx, 8
    or eax, edx
    mov edx, r11d                       ; blue
    sub edx, 30
    mov r9d, 0
    cmovs edx, r9d
    or eax, edx
    stosd
    dec ecx
    jnz .l
    ret

cf_posterize:
    CF_LINEAR
.l: lodsd
    and eax, 0x00C0C0C0
    or eax, 0x00202020
    stosd
    dec ecx
    jnz .l
    ret

cf_thermal:
    CF_LINEAR
    lea r8, [cf_thermal_pal]
.l: lodsd
    CF_LUMA
    mov eax, [r8 + r11*4]
    stosd
    dec ecx
    jnz .l
    ret

; ===================== spatial filters =====================================
; cf_xy_run calls the routine in rbx for every pixel with r12d = y, r13d = x;
; the routine returns the output pixel in eax. Routines may clobber
; rax rcx rdx rsi rdi rbp r8-r11 r15, not rbx r12-r14.

cf_xy_run:
    mov r14, [cf_fdst]
    xor r12d, r12d
.y: xor r13d, r13d
.x: call rbx
    mov [r14], eax
    add r14, 4
    inc r13d
    cmp r13d, [cf_fw]
    jb .x
    inc r12d
    cmp r12d, [cf_fh]
    jb .y
    ret

; ecx = x, edx = y (signed, clamped to the frame) -> eax = source pixel
cf_fetch:
    test ecx, ecx
    jns .x1
    xor ecx, ecx
.x1:
    mov r10d, [cf_fw]
    dec r10d
    cmp ecx, r10d
    jle .x2
    mov ecx, r10d
.x2:
    test edx, edx
    jns .y1
    xor edx, edx
.y1:
    mov r10d, [cf_fh]
    dec r10d
    cmp edx, r10d
    jle .y2
    mov edx, r10d
.y2:
    imul edx, [cf_fw]
    add edx, ecx
    mov r10, [cf_fsrc]
    mov eax, [r10 + rdx*4]
    ret

; eax = signed sine (-127..127) of angle al
%macro CF_SINE 0
    movzx eax, al
    lea r10, [cf_sin_tab]
    movsx eax, byte [r10 + rax]
%endmacro

cf_pixelate: lea rbx, [cfp_pixelate]
            jmp cf_xy_run
cf_mirror:   lea rbx, [cfp_mirror]
            jmp cf_xy_run
cf_kaleido:  lea rbx, [cfp_kaleido]
            jmp cf_xy_run
cf_ripple:   lea rbx, [cfp_ripple]
            jmp cf_xy_run
cf_rgbsplit: lea rbx, [cfp_rgbsplit]
            jmp cf_xy_run
cf_night:    lea rbx, [cfp_night]
            jmp cf_xy_run

; 16x16 blocks
cfp_pixelate:
    mov ecx, r13d
    and ecx, -16
    add ecx, 8
    mov edx, r12d
    and edx, -16
    add edx, 8
    jmp cf_fetch

; left half reflected onto the right half
cfp_mirror:
    mov ecx, r13d
    mov eax, [cf_fw]
    shr eax, 1
    cmp ecx, eax
    jb .ok
    mov ecx, [cf_fw]
    dec ecx
    sub ecx, r13d
.ok:
    mov edx, r12d
    jmp cf_fetch

; top-left quarter reflected into all four quarters
cfp_kaleido:
    mov ecx, r13d
    mov eax, [cf_fw]
    shr eax, 1
    cmp ecx, eax
    jb .xo
    mov ecx, [cf_fw]
    dec ecx
    sub ecx, r13d
.xo:
    mov edx, r12d
    mov eax, [cf_fh]
    shr eax, 1
    cmp edx, eax
    jb .yo
    mov edx, [cf_fh]
    dec edx
    sub edx, r12d
.yo:
    jmp cf_fetch

; rings spreading out from the centre, like a stone dropped in a pond
cfp_ripple:
    mov eax, [cf_fw]
    shr eax, 1
    mov r8d, r13d
    sub r8d, eax                        ; dx
    mov eax, [cf_fh]
    shr eax, 1
    mov r9d, r12d
    sub r9d, eax                        ; dy
    mov eax, r8d                        ; |dx|
    cdq
    xor eax, edx
    sub eax, edx
    mov ecx, r9d                        ; |dy|
    mov edx, ecx
    sar edx, 31
    xor ecx, edx
    sub ecx, edx
    cmp eax, ecx                        ; dist ~ max + min/2
    jae .m
    xchg eax, ecx
.m: shr ecx, 1
    add eax, ecx
    lea r11d, [rax + 1]                 ; dist + 1 (divisor)
    imul eax, eax, 3
    mov edx, [cf_fframe]
    shl edx, 3
    sub eax, edx                        ; phase = dist*3 - frame*8
    CF_SINE
    sar eax, 4                          ; push of -8..7 px
    mov ebp, eax
    mov eax, r8d                        ; x + dx*push/dist
    imul eax, ebp
    cdq
    idiv r11d
    lea r15d, [r13 + rax]
    mov eax, r9d                        ; y + dy*push/dist
    imul eax, ebp
    cdq
    idiv r11d
    lea edx, [r12 + rax]
    mov ecx, r15d
    jmp cf_fetch

; red and blue drift apart and back (chromatic glitch)
cfp_rgbsplit:
    mov eax, [cf_fframe]
    shl eax, 2
    CF_SINE
    sar eax, 4
    add eax, 9                          ; 1..16 px
    mov r15d, eax
    mov ecx, r13d
    sub ecx, r15d
    mov edx, r12d
    call cf_fetch
    and eax, 0x00FF0000
    mov ebp, eax
    mov ecx, r13d
    mov edx, r12d
    call cf_fetch
    and eax, 0x0000FF00
    or ebp, eax
    lea ecx, [r13 + r15]
    mov edx, r12d
    call cf_fetch
    and eax, 0x000000FF
    or eax, ebp
    ret

; green night-vision goggles: grain + scanlines
cfp_night:
    mov ecx, r13d
    mov edx, r12d
    call cf_fetch
    CF_LUMA
    mov eax, r13d                       ; cheap per-pixel noise hash
    imul eax, eax, 73856093
    mov edx, r12d
    imul edx, edx, 19349663
    xor eax, edx
    mov edx, [cf_fframe]
    imul edx, edx, 83492791
    xor eax, edx
    mov edx, eax                        ; scramble the bits
    shr edx, 13
    xor eax, edx
    imul eax, eax, 0x5BD1E995
    mov edx, eax
    shr edx, 15
    xor eax, edx
    shr eax, 27                         ; grain 0..31
    lea eax, [r11 + rax]
    imul eax, eax, 5
    shr eax, 2                          ; boost 1.25x
    mov edx, 255
    cmp eax, edx
    cmova eax, edx
    test r12d, 1                        ; darker odd lines
    jz .s
    shr eax, 1
    mov edx, eax
    shr edx, 1
    add eax, edx
.s: mov ecx, eax                        ; 0x00 rr gg bb with g = v
    shl ecx, 8
    shr eax, 3
    or ecx, eax
    shl eax, 16
    or eax, ecx
    ret

; ===================== tables and variables ================================

align 8
cf_fsrc:   dq 0
cf_fdst:   dq 0
cf_fw:     dd 0
cf_fh:     dd 0
cf_fframe: dd 0

align 4
cf_filter_jump:
    dd cf_copy - cf_filter_jump
    dd cf_ripple - cf_filter_jump
    dd cf_kaleido - cf_filter_jump
    dd cf_thermal - cf_filter_jump
    dd cf_night - cf_filter_jump
    dd cf_rgbsplit - cf_filter_jump
    dd cf_sepia - cf_filter_jump
    dd cf_posterize - cf_filter_jump
    dd cf_pixelate - cf_filter_jump
    dd cf_mirror - cf_filter_jump

cf_filter_names:
    dd cf_fn0 - cf_filter_names
    dd cf_fn1 - cf_filter_names
    dd cf_fn2 - cf_filter_names
    dd cf_fn3 - cf_filter_names
    dd cf_fn4 - cf_filter_names
    dd cf_fn5 - cf_filter_names
    dd cf_fn6 - cf_filter_names
    dd cf_fn7 - cf_filter_names
    dd cf_fn8 - cf_filter_names
    dd cf_fn9 - cf_filter_names
cf_fn0: db "Normal", 0
cf_fn1: db "Ripple", 0
cf_fn2: db "Kaleidoscope", 0
cf_fn3: db "Thermal", 0
cf_fn4: db "Night vision", 0
cf_fn5: db "RGB split", 0
cf_fn6: db "Sepia", 0
cf_fn7: db "Posterize", 0
cf_fn8: db "Pixelate", 0
cf_fn9: db "Twin", 0

align 4
cf_sin_tab:
    db 0,3,6,9,12,16,19,22,25,28,31,34,37,40,43,46
    db 49,51,54,57,60,63,65,68,71,73,76,78,81,83,85,88
    db 90,92,94,96,98,100,102,104,106,107,109,111,112,113,115,116
    db 117,118,120,121,122,122,123,124,125,125,126,126,126,127,127,127
    db 127,127,127,127,126,126,126,125,125,124,123,122,122,121,120,118
    db 117,116,115,113,112,111,109,107,106,104,102,100,98,96,94,92
    db 90,88,85,83,81,78,76,73,71,68,65,63,60,57,54,51
    db 49,46,43,40,37,34,31,28,25,22,19,16,12,9,6,3
    db 0,-3,-6,-9,-12,-16,-19,-22,-25,-28,-31,-34,-37,-40,-43,-46
    db -49,-51,-54,-57,-60,-63,-65,-68,-71,-73,-76,-78,-81,-83,-85,-88
    db -90,-92,-94,-96,-98,-100,-102,-104,-106,-107,-109,-111,-112,-113,-115,-116
    db -117,-118,-120,-121,-122,-122,-123,-124,-125,-125,-126,-126,-126,-127,-127,-127
    db -127,-127,-127,-127,-126,-126,-126,-125,-125,-124,-123,-122,-122,-121,-120,-118
    db -117,-116,-115,-113,-112,-111,-109,-107,-106,-104,-102,-100,-98,-96,-94,-92
    db -90,-88,-85,-83,-81,-78,-76,-73,-71,-68,-65,-63,-60,-57,-54,-51
    db -49,-46,-43,-40,-37,-34,-31,-28,-25,-22,-19,-16,-12,-9,-6,-3
cf_thermal_pal:
    dd 0x000000,0x000003,0x000006,0x00000A,0x00000D,0x000010,0x000013,0x000016
    dd 0x00001A,0x00001D,0x000020,0x000023,0x000026,0x00002A,0x00002D,0x000030
    dd 0x000033,0x000036,0x00003A,0x00003D,0x000040,0x000043,0x000046,0x00004A
    dd 0x00004D,0x000050,0x000053,0x000056,0x00005A,0x00005D,0x000060,0x000063
    dd 0x000066,0x00006A,0x00006D,0x000070,0x000073,0x000076,0x00007A,0x00007D
    dd 0x000080,0x000083,0x000086,0x00008A,0x00008D,0x000090,0x000093,0x000096
    dd 0x00009A,0x00009D,0x0000A0,0x0300A0,0x0600A0,0x0A00A0,0x0D00A0,0x1000A0
    dd 0x1300A0,0x1600A0,0x1A00A0,0x1D00A0,0x2000A0,0x2300A0,0x2600A0,0x2A00A0
    dd 0x2D00A0,0x3000A0,0x3300A0,0x3600A0,0x3A00A0,0x3D00A0,0x4000A0,0x4300A0
    dd 0x4600A0,0x4A00A0,0x4D00A0,0x5000A0,0x5300A0,0x5600A0,0x5A00A0,0x5D00A0
    dd 0x6000A0,0x6300A0,0x6600A0,0x6A00A0,0x6D00A0,0x7000A0,0x7300A0,0x7600A0
    dd 0x7A00A0,0x7D00A0,0x8000A0,0x8300A0,0x8600A0,0x8A00A0,0x8D00A0,0x9000A0
    dd 0x9300A0,0x9600A0,0x9A00A0,0x9D00A0,0xA000A0,0xA2009D,0xA4009A,0xA60096
    dd 0xA80093,0xAA0090,0xAB008D,0xAD008A,0xAF0086,0xB10083,0xB30080,0xB5007D
    dd 0xB7007A,0xB90076,0xBB0073,0xBC0070,0xBE006D,0xC0006A,0xC20066,0xC40063
    dd 0xC60060,0xC8005D,0xCA005A,0xCC0056,0xCE0053,0xD00050,0xD1004D,0xD3004A
    dd 0xD50046,0xD70043,0xD90040,0xDB003D,0xDD003A,0xDF0036,0xE10033,0xE20030
    dd 0xE4002D,0xE6002A,0xE80026,0xEA0023,0xEC0020,0xEE001D,0xF0001A,0xF20016
    dd 0xF40013,0xF60010,0xF7000D,0xF9000A,0xFB0006,0xFD0003,0xFF0000,0xFF0400
    dd 0xFF0800,0xFF0C00,0xFF1000,0xFF1400,0xFF1800,0xFF1C00,0xFF2000,0xFF2400
    dd 0xFF2800,0xFF2C00,0xFF3000,0xFF3400,0xFF3800,0xFF3C00,0xFF4000,0xFF4400
    dd 0xFF4800,0xFF4C00,0xFF5000,0xFF5400,0xFF5800,0xFF5C00,0xFF6000,0xFF6400
    dd 0xFF6800,0xFF6C00,0xFF7000,0xFF7400,0xFF7800,0xFF7C00,0xFF8000,0xFF8400
    dd 0xFF8800,0xFF8C00,0xFF9000,0xFF9400,0xFF9800,0xFF9C00,0xFFA000,0xFFA400
    dd 0xFFA800,0xFFAC00,0xFFB000,0xFFB400,0xFFB800,0xFFBC00,0xFFC000,0xFFC400
    dd 0xFFC800,0xFFCC00,0xFFD000,0xFFD400,0xFFD800,0xFFDC00,0xFFDD05,0xFFDD0A
    dd 0xFFDE0F,0xFFDF14,0xFFE01A,0xFFE01F,0xFFE124,0xFFE229,0xFFE22E,0xFFE333
    dd 0xFFE438,0xFFE43D,0xFFE542,0xFFE647,0xFFE64C,0xFFE752,0xFFE857,0xFFE95C
    dd 0xFFE961,0xFFEA66,0xFFEB6B,0xFFEB70,0xFFEC75,0xFFED7A,0xFFEE80,0xFFEE85
    dd 0xFFEF8A,0xFFF08F,0xFFF094,0xFFF199,0xFFF29E,0xFFF2A3,0xFFF3A8,0xFFF4AD
    dd 0xFFF4B2,0xFFF5B8,0xFFF6BD,0xFFF7C2,0xFFF7C7,0xFFF8CC,0xFFF9D1,0xFFF9D6
    dd 0xFFFADB,0xFFFBE0,0xFFFCE6,0xFFFCEB,0xFFFDF0,0xFFFEF5,0xFFFEFA,0xFFFFFF
