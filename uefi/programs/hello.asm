; hello.asm - the smallest useful AsmOS program
;   nasm -f bin hello.asm -o hello.bin      then in AsmOS:  run hello.bin Ada
%include "asmos.inc"

    lea rdi, [greeting]
    api PUTS
    cmp byte [rsi], 0           ; any arguments?
    je .done
    lea rdi, [you_said]
    api PUTS
    mov rdi, 0xFFD166           ; yellow
    api COLOR
    mov rdi, rsi
    api PUTS
    mov rdi, 0xD8DEE9           ; back to the normal colour
    api COLOR
    mov rdi, 10
    api PUTC
.done:
    xor eax, eax                ; exit code 0
    ret

greeting db "Hello from a program loaded off the disk!", 10, 0
you_said db "Your arguments: ", 0
