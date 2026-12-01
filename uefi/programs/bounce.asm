; bounce.asm - a bouncing square; press any key to stop
%include "asmos.inc"

SIZE equ 48

    api CLEAR_SCREEN
    api SCREEN_SIZE
    sub rax, SIZE
    mov r12, rax                ; largest x
    sub rdx, SIZE
    mov r13, rdx                ; largest y
    mov rbx, 100                ; x
    mov rbp, 60                 ; y
    mov r10, 6                  ; dx
    mov r11, 4                  ; dy
    xor r14d, r14d              ; frame counter (colour)
.frame:
    mov rdi, rbx                ; erase the old square
    mov rsi, rbp
    mov rdx, SIZE
    mov rcx, SIZE
    xor r8d, r8d
    api RECT
    add rbx, r10                ; move, bouncing off the edges
    cmp rbx, 0
    jg .x_low_ok
    xor ebx, ebx
    neg r10
.x_low_ok:
    cmp rbx, r12
    jl .x_ok
    mov rbx, r12
    neg r10
.x_ok:
    add rbp, r11
    cmp rbp, 0
    jg .y_low_ok
    xor ebp, ebp
    neg r11
.y_low_ok:
    cmp rbp, r13
    jl .y_ok
    mov rbp, r13
    neg r11
.y_ok:
    inc r14                     ; cycle through colours
    mov r8, r14
    shl r8, 3
    and r8, 0xFF
    shl r8, 8
    or r8, 0xFF3060
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, SIZE
    mov rcx, SIZE
    api RECT
    mov rdi, 16
    api SLEEP
    api KEY
    test rax, rax
    jz .frame
    xor eax, eax
    ret
