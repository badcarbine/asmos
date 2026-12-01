; crash.asm - deliberately divides by zero, to show AsmOS catching a crash
; and reporting where in the file it happened (compare with: nasm -l crash.lst)
%include "asmos.inc"

    lea rdi, [msg]
    api PUTS
    mov rax, 1
    xor ecx, ecx
    div rcx                     ; #DE: divide error
    ret                         ; never reached

msg db "About to divide by zero...", 10, 0
