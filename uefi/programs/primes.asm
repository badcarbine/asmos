; primes.asm - print the prime numbers below a limit (default 200)
;   run primes.bin        or        run primes.bin 1000
%include "asmos.inc"

    mov rbx, 200                ; limit
    cmp byte [rsi], 0
    je .start
    xor ebx, ebx                ; parse a decimal argument
.digit:
    movzx eax, byte [rsi]
    sub eax, '0'
    cmp eax, 9
    ja .start
    imul rbx, rbx, 10
    add rbx, rax
    inc rsi
    jmp .digit
.start:
    xor r12d, r12d              ; primes found
    mov r13, 2                  ; candidate
.candidate:
    cmp r13, rbx
    jae .done
    mov rcx, 2                  ; trial divisor
.trial:
    mov rax, rcx
    mul rcx                     ; rcx * rcx > candidate?  then it is prime
    cmp rax, r13
    ja .prime
    mov rax, r13
    xor edx, edx
    div rcx
    test rdx, rdx
    jz .next                    ; divisible: not prime
    inc rcx
    jmp .trial
.prime:
    mov rdi, r13
    api PRINT_DEC
    mov rdi, ' '
    api PUTC
    inc r12
.next:
    inc r13
    jmp .candidate
.done:
    mov rdi, 10
    api PUTC
    mov rdi, r12
    api PRINT_DEC
    lea rdi, [found]
    api PUTS
    xor eax, eax
    ret

found db " primes found.", 10, 0
