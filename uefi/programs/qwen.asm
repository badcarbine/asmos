; =============================================================================
;  qwen.asm - chat with Qwen3-Coder-30B-A3B on AsmOS, on the CPU
;
;  Build:  nasm -f bin qwen.asm -o qwen.bin      (needs llm.inc, asmos.inc)
;  Run:    run /programs/qwen.bin [model] [ctx=N] [threads=N] [greedy] [classic]
;
;  The model is a GGUF file on the USB stick. FAT32 can't hold a file over
;  4 GB, so a big model is split into parts that are read back to back:
;      \models\qwen3coder.gguf.000, .001, .002, ...
;  (tools/split-model.sh makes them). A model small enough for one file can
;  be used as it is: run qwen.bin \models\small.gguf
;
;  With no model named, qwen picks by memory: of these, the first that is on
;  the stick and fits (the file plus room for an 8K context):
;      \models\qwen3coder-q6k.gguf   Q6_K    (24.5 GB: for 32 GB machines)
;      \models\qwen3coder-q4k.gguf   Q4_K_M  (18.6 GB)
;      \models\qwen3coder-q3k.gguf   Q3_K_S  (13.3 GB: for 16 GB machines)
;      \models\qwen3coder.gguf       any
;  If none fits, the smallest found is tried (and the error says why).
;
;  The whole file is read into memory once, then every processor core runs
;  the engine in llm.inc (AVX2): the boot processor here, the others started
;  through the firmware's MP Services protocol. The GTX 1050 can't help:
;  AsmOS has no NVIDIA driver, and its 3 GB couldn't hold the model anyway,
;  so the weights stay in the 32 GB of main memory, whose bandwidth sets the
;  speed (about 10-17 tokens/s on the Nitro AN515-54).
;
;  In the chat: type a message and press Enter. End a line with \ to go on
;  to another line. Any key stops the answer. /reset forgets the
;  conversation, /exit quits, /help lists the commands.
; =============================================================================
%include "asmos.inc"

BS_ALLOC_PAGES  equ 40
BS_FREE_PAGES   equ 48
BS_ALLOC_POOL   equ 64
BS_FREE_POOL    equ 72
BS_CREATE_EVENT equ 80
BS_CLOSE_EVENT  equ 112
BS_CHECK_EVENT  equ 120
BS_HANDLE_PROT  equ 152
BS_STALL        equ 248
BS_LOCATE_HBUF  equ 312
BS_LOCATE_PROT  equ 320

F_OPEN          equ 8           ; EFI_FILE_PROTOCOL
F_CLOSE         equ 16
F_READ          equ 32
F_GETPOS        equ 48
F_SETPOS        equ 56
F_WRITE         equ 40
F_FLUSH         equ 80

MAX_PARTS       equ 64
READ_CHUNK      equ 64 * 1024 * 1024
DEFAULT_CTX     equ 32768
LINE_MAX        equ 16000       ; bytes of one message
SCRATCH         equ 64 * 1024   ; message + chat template + token text

C_TEXT          equ 0xD8DEE9    ; colours
C_CODE          equ 0x9FE7B0
C_INFO          equ 0x8899AA
C_USER          equ 0xFFD166
C_ERR           equ 0xFF7070
C_TITLE         equ 0x88C0D0

%macro GUID 11
    dd %1
    dw %2, %3
    db %4, %5, %6, %7, %8, %9, %10, %11
%endmacro

; print a literal: PR 'text'
%macro PR 1
    jmp %%skip
%%s db %1, 0
%%skip:
    push rsi
    lea rsi, [%%s]
    call out_s
    pop rsi
%endmacro

%macro COLOR 1
    push rdi
    mov edi, %1
    call set_color
    pop rdi
%endmacro

; call an llm_* function (Microsoft x64 convention, arguments in RCX, RDX,
; R8, R9) through the aligned-stack helper
%macro LLM 1
    lea rax, [%1]
    call efi
%endmacro

; ---- entry ----------------------------------------------------------------------
start:
    mov [q_api], r15
    mov [q_args], rsi
    api TEXT_SIZE
    mov [q_cols], eax
    api SYSTEM_TABLE
    mov [q_st], rax
    mov rax, [rax + 96]
    mov [q_bs], rax
    mov dword [q_ctx], DEFAULT_CTX
    mov qword [efi_a7], 0

    COLOR C_TITLE
    PR {'Qwen3-Coder for AsmOS - a local coding assistant on the CPU', 10}
    COLOR C_INFO

    ; ---- the processor must have AVX2, FMA and F16C ----
    mov eax, 1
    cpuid
    mov [q_cpu1c], ecx
    mov eax, ecx
    and eax, (1 << 12) | (1 << 26) | (1 << 28) | (1 << 29)   ; FMA XSAVE AVX F16C
    cmp eax, (1 << 12) | (1 << 26) | (1 << 28) | (1 << 29)
    jne .nocpu
    mov eax, 7
    xor ecx, ecx
    cpuid
    bt ebx, 5                   ; AVX2
    jnc .nocpu
    call avx_on

    rdtsc                       ; time-stamp counter rate, for tokens/s
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    mov ecx, 50000              ; 50 ms
    mov rax, [q_bs]
    mov rax, [rax + BS_STALL]
    call efi
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12
    imul rax, rax, 20
    mov [q_hz], rax

    call parse_args
    jc .fail

    ; ---- find and measure the model file(s) ----
    cmp byte [q_auto], 0
    je .named
    call pick_model             ; the best one on the stick, if any
    setnc byte [q_stick]
    call net_offer              ; and the Mac's, if started from the network
    cmp eax, 1
    je .found                   ; load it from the Mac
    cmp eax, 2
    jne .nonet
    cmp byte [q_stick], 0       ; "no": the stick's, or nothing
    jne .found
    COLOR C_INFO
    PR {'Not loading a model.', 10}
    jmp .fail
.nonet:
    cmp byte [q_stick], 0
    jne .found
    COLOR C_ERR
    PR {'No model found on the USB stick. Put one in \models as', 10}
    PR {'  qwen3coder-q6k.gguf (32 GB of memory), qwen3coder-q4k.gguf,', 10}
    PR {'  qwen3coder-q3k.gguf (16 GB) or qwen3coder.gguf, whole or in parts', 10}
    PR {'  (.000, .001, ...): see tools/split-model.sh in the AsmOS repository.', 10}
    jmp .fail
.named:
    call find_model
    jnc .found
    COLOR C_ERR
    PR 'Model not found. Put it on the USB stick as '
    lea rsi, [q_name]
    call out_w
    PR ' (or in parts: '
    lea rsi, [q_name]
    call out_w
    PR {'.000, .001, ...).', 10}
    PR {'See tools/split-model.sh in the AsmOS repository.', 10}
    jmp .fail
.found:
    cmp byte [q_classic], 0     ; the dashboard: its look and a loading
    jne .term                   ; window first, before the model
    call boot_begin
.term:
    PR 'Model: '
    cmp byte [q_net], 0
    je .stickname
    lea rsi, [q_nname]
    call out_s
    PR ' from the Mac'
    jmp .one
.stickname:
    lea rsi, [q_name]
    call out_w
    cmp dword [q_split], 0
    je .one
    PR '.000 - .'
    mov eax, [q_nparts]
    dec eax
    call out_3
.one:
    PR ', '
    mov rax, [q_total]
    call out_size
    cmp byte [q_auto], 0
    je .pnl
    PR ' (picked for '
    mov rax, [q_free]
    call out_size
    PR ' of free memory)'
.pnl:
    call nl

    ; ---- memory for the whole file, then read it ----
    mov rcx, [q_total]
    call alloc_pages
    mov [q_model], rax
    test rax, rax
    jnz .read
    call close_parts
    COLOR C_ERR
    PR 'Not enough free memory for the model ('
    mov rax, [q_total]
    call out_size
    PR {').', 10}
    jmp .fail
.read:
    cmp byte [q_net], 0
    jne .readnet
    call read_model
    jc .fail_model
    jmp .open
.readnet:
    call read_model_net
    jc .fail_model

    ; ---- open the model: working memory for the chosen context ----
.open:
    mov rcx, [q_model]
    mov rdx, [q_total]
    mov r8d, [q_ctx]
    LLM llm_open
    test rax, rax
    jns .opened
    mov rbx, rax
    COLOR C_ERR
    PR 'This model can not be used: '
    mov rcx, rbx
    LLM llm_errstr
    mov rsi, rax
    call out_s
    call nl
    jmp .fail_model
.opened:
    mov [q_worksz], rax
    mov rcx, rax
    call alloc_pages
    mov [q_work], rax
    test rax, rax
    jnz .gotwork
    cmp dword [q_ctx], 2048     ; too big: try a shorter context
    jbe .nowork
    shr dword [q_ctx], 1
    jmp .open
.nowork:
    COLOR C_ERR
    PR {'Not enough memory left to run the model.', 10}
    jmp .fail_model
.gotwork:

    ; ---- processors ----
    mov dword [q_nthreads], 1
    lea rcx, [guid_mp]
    xor edx, edx
    lea r8, [q_mp]
    mov rax, [q_bs]
    mov rax, [rax + BS_LOCATE_PROT]
    call efi
    test rax, rax
    jnz .nmp
    mov rcx, [q_mp]
    lea rdx, [q_tmp]
    lea r8, [q_tmp2]
    mov rax, [rcx + 0]          ; GetNumberOfProcessors
    call efi
    test rax, rax
    jnz .nmp
    mov rax, [q_tmp2]           ; enabled ones
    test eax, eax
    jz .nmp
    cmp eax, 256
    jbe .nmax
    mov eax, 256
.nmax:
    mov ecx, [q_want]
    test ecx, ecx
    jz .nset
    cmp ecx, eax
    jae .nset
    mov eax, ecx
.nset:
    mov [q_nthreads], eax
.nmp:
    mov rcx, [q_work]
    mov edx, [q_nthreads]
    LLM llm_setup
    test rax, rax
    jz .setup
    COLOR C_ERR
    PR {'The engine could not be set up.', 10}
    jmp .fail_work
.setup:
    bt dword [q_cpu1c], 3       ; MONITOR/MWAIT: idle cores sleep
    jnc .nomw
    mov ecx, 1
    LLM llm_set_mwait
.nomw:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rcx, rax
    LLM llm_seed
    call proc_info              ; for the System panel
    call start_aps
    LLM llm_close_workers
    mov [q_nworkers], eax

    ; ---- special tokens ----
    lea rcx, [s_imend]
    mov edx, 10
    LLM llm_token_id
    mov [q_imend], eax
    lea rcx, [s_nl]
    mov edx, 1
    lea r8, [q_tmp]
    mov r9d, 1
    LLM llm_tokenize
    mov eax, [q_tmp]
    mov [q_nltok], eax
    lea rcx, [s_tc_open]        ; tool-call markers (single tokens in Qwen3)
    mov edx, 11
    LLM llm_token_id
    mov [u_tc_open], eax
    lea rcx, [s_tc_close]
    mov edx, 12
    LLM llm_token_id
    mov [u_tc_close], eax

    mov ecx, LG_CTX             ; the context the engine settled on
    LLM llm_get
    mov [q_ctx], eax
    mov rcx, SCRATCH            ; message, template and token text
    call alloc_pages
    mov [q_scr], rax
    mov ecx, [q_ctx]            ; prompt tokens
    shl rcx, 2
    call alloc_pages
    mov [q_toks], rax
    test rax, rax
    jz .nomem2
    cmp qword [q_scr], 0
    jne .ready
.nomem2:
    COLOR C_ERR
    PR {'Not enough memory.', 10}
    jmp .fail_all

.ready:
    COLOR C_INFO
    mov ecx, LG_LAYERS
    LLM llm_get
    call out_dec
    PR ' layers, '
    mov ecx, LG_ARCH
    LLM llm_get
    cmp eax, 1
    jne .dense
    mov ecx, LG_EXPERTS
    LLM llm_get
    call out_dec
    PR ' experts ('
    mov ecx, LG_EXPUSED
    LLM llm_get
    call out_dec
    PR ' per token), '
    jmp .ctxp
.dense:
    PR 'dense, '
.ctxp:
    PR 'context '
    mov eax, [q_ctx]
    call out_dec
    PR ' tokens, '
    mov eax, [q_nworkers]
    inc eax
    call out_dec
    PR ' cores, '
    mov rax, [q_worksz]
    call out_size
    PR {' working memory', 10}
    cmp dword [q_nworkers], 0
    jne .chat
    mov eax, [q_nthreads]
    cmp eax, 1
    jbe .chat
    COLOR C_ERR
    PR {'The other cores did not start: running on one core (slow).', 10}
.chat:
    cmp byte [q_classic], 0     ; the dashboard, or the plain terminal chat
    jne .classic
    call ui_main
    jmp .fail_all
.classic:
    COLOR C_INFO
    PR {'Type a message and press Enter (\ at the end of a line continues it).', 10}
    PR {'Any key stops an answer. /help for commands.', 10}
    call chat

.fail_all:
    call stop_aps
.fail_work:
    mov rax, [q_work]
    mov rcx, [q_worksz]
    call free_pages
.fail_model:
    mov rax, [q_model]
    mov rcx, [q_total]
    call free_pages
    mov rax, [q_scr]
    mov rcx, SCRATCH
    call free_pages
    mov rax, [q_toks]
    mov ecx, [q_ctx]
    shl rcx, 2
    call free_pages
    call close_root
    call boot_exit
    COLOR C_TEXT
    xor eax, eax
    ret
.nocpu:
    COLOR C_ERR
    PR {'This program needs a processor with AVX2, FMA and F16C (Intel Haswell or', 10}
    PR {'newer, AMD Zen).', 10}
.fail:
    call close_root
    call boot_exit
    COLOR C_TEXT
    mov eax, 1
    ret

; ---- AVX on this processor (CR4.OSXSAVE, XCR0 = x87 | SSE | AVX) ---------------------
avx_on:
    push rax
    push rcx
    push rdx
    mov rax, cr4
    or eax, 1 << 18
    mov cr4, rax
    xor ecx, ecx
    xgetbv
    or eax, 7
    xor ecx, ecx
    xsetbv
    pop rdx
    pop rcx
    pop rax
    ret

; ---- arguments: [model path] [ctx=N] [threads=N] [greedy] -------------------------------
parse_args:
    mov byte [q_auto], 1        ; no model named: chosen by memory
    lea rsi, [w_default]        ; default name
    lea rdi, [q_name]
.cp:
    lodsw
    stosw
    test ax, ax
    jnz .cp
    mov rsi, [q_args]
.word:
    cmp byte [rsi], ' '
    jne .w1
    inc rsi
    jmp .word
.w1:
    cmp byte [rsi], 0
    je .ok
    lea rdi, [a_ctx]
    call prefix
    jne .w2
    call get_num
    cmp eax, 256
    jb .bad
    mov [q_ctx], eax
    jmp .word
.w2:
    lea rdi, [a_threads]
    call prefix
    jne .w3
    call get_num
    test eax, eax
    jz .bad
    mov [q_want], eax
    jmp .word
.w3:
    lea rdi, [a_greedy]
    call prefix
    jne .w4
    mov dword [q_sp + SP_TEMP], 0
    jmp .word
.w4:
    lea rdi, [a_classic]
    call prefix
    jne .w5
    mov byte [q_classic], 1
    jmp .word
.w5:
    cmp byte [rsi], '-'
    je .bad
    mov byte [q_auto], 0
    lea rdi, [q_name]           ; the model's path, '/' or '\'
    xor ecx, ecx
    mov al, [rsi]
    cmp al, '/'
    je .p
    cmp al, '\'
    je .p
    mov word [rdi], '\'
    add rdi, 2
.p:
    mov al, [rsi]
    cmp al, ' '
    je .pend
    test al, al
    jz .pend
    cmp ecx, 250
    jae .bad
    cmp al, '/'
    jne .p1
    mov al, '\'
.p1:
    movzx eax, al
    stosw
    inc rsi
    inc ecx
    jmp .p
.pend:
    mov word [rdi], 0
    jmp .word
.ok:
    clc
    ret
.bad:
    COLOR C_ERR
    PR {'usage: run qwen.bin [model path] [ctx=N] [threads=N] [greedy] [classic]', 10}
    stc
    ret

; RSI = text, RDI = lower-case word -> ZF=1 and RSI past it if the text starts so
prefix:
    push rsi
.l:
    mov al, [rdi]
    test al, al
    jz .yes
    mov ah, [rsi]
    or ah, 0x20
    cmp al, ah
    jne .no
    inc rsi
    inc rdi
    jmp .l
.yes:
    add rsp, 8
    cmp al, al
    ret
.no:
    pop rsi
    ret                         ; ZF=0 from the compare

; RSI = digits -> EAX (RSI past them)
get_num:
    xor eax, eax
.l:
    movzx ecx, byte [rsi]
    sub ecx, '0'
    cmp ecx, 9
    ja .r
    imul eax, eax, 10
    add eax, ecx
    inc rsi
    jmp .l
.r:
    ret

; ---- UEFI calls ---------------------------------------------------------------------
; RAX = function, RCX, RDX, R8, R9 = arguments 1-4, R10 = 5th, R11 = 6th,
; [efi_a7] = 7th. Returns RAX. RCX, RDX, R8-R11 (and XMM0-5) are not kept.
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

; RCX = bytes -> RAX = page-aligned memory, or 0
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
    lea r9, [q_tmp]
    mov rax, [q_bs]
    mov rax, [rax + BS_ALLOC_PAGES]
    call efi
    test rax, rax
    mov eax, 0
    jnz .r
    mov rax, [q_tmp]
.r:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    ret

; RAX = memory from alloc_pages (0 = nothing), RCX = the same byte count
free_pages:
    test rax, rax
    jz .r
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    lea rdx, [rcx + 4095]
    shr rdx, 12
    mov rcx, rax
    mov rax, [q_bs]
    mov rax, [rax + BS_FREE_PAGES]
    call efi
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
.r:
    ret

; ---- finding the model ------------------------------------------------------------
; Every FAT volume the firmware knows is tried, for q_name or q_name.000...
; -> CF=0: q_files / q_sizes / q_nparts / q_total set, files open
find_model:
    push rbx
    push r12
    push r13
    push r14
    mov ecx, 2                  ; ByProtocol
    lea rdx, [guid_sfs]
    xor r8d, r8d
    lea r9, [q_tmp]
    lea r10, [q_tmp2]
    mov rax, [q_bs]
    mov rax, [rax + BS_LOCATE_HBUF]
    call efi
    test rax, rax
    jnz .none
    mov r12, [q_tmp2]           ; handles
    mov r13, [q_tmp]
    xor r14d, r14d
.h:
    cmp r14, r13
    jae .notfound
    mov rcx, [r12 + r14 * 8]
    lea rdx, [guid_sfs]
    lea r8, [q_tmp]
    mov rax, [q_bs]
    mov rax, [rax + BS_HANDLE_PROT]
    call efi
    test rax, rax
    jnz .next
    mov rcx, [q_tmp]            ; OpenVolume
    lea rdx, [q_root]
    mov rax, [rcx + 8]
    call efi
    test rax, rax
    jnz .next
    call open_parts
    jnc .found
    mov rcx, [q_root]
    mov rax, [rcx + F_CLOSE]
    call efi
    mov qword [q_root], 0       ; (closed: not to be used or closed again)
.next:
    inc r14
    jmp .h
.found:
    call free_hbuf
    clc
    jmp .r
.notfound:
    call free_hbuf
.none:
    stc
.r:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
free_hbuf:
    mov rcx, r12
    mov rax, [q_bs]
    mov rax, [rax + BS_FREE_POOL]
    jmp efi

; ---- no model named: the best one on the stick that fits in memory ---------------
; Tries q_models in order (largest first) and keeps the first whose file
; plus FIT_RESERVE fits in the free memory; if none fits, the smallest one
; found. -> CF=0 with the model's parts open (as find_model), CF=1 if none.
FIT_RESERVE equ 1536 * 1024 * 1024  ; KV cache for 8K tokens and work memory
pick_model:
    push rbx
    push r12
    call mem_free
    mov [q_free], rax
    xor ebx, ebx                ; candidate
.l:
    cmp ebx, N_MODELS
    jae .none
    call model_name
    call find_model
    jc .n
    mov rax, [q_total]
    add rax, FIT_RESERVE
    cmp rax, [q_free]
    jbe .ok
    call close_parts            ; too big for this machine
    call close_root
.n:
    inc ebx
    jmp .l
.none:                          ; none fits: the smallest one found
    mov ebx, N_MODELS
.s:
    test ebx, ebx
    jz .no
    dec ebx
    call model_name
    call find_model
    jnc .ok
    jmp .s
.no:
    stc
    jmp .r
.ok:
    clc
.r:
    pop r12
    pop rbx
    ret

; EBX = candidate -> q_name = its path
model_name:
    push rsi
    push rdi
    lea rsi, [q_models]
    mov eax, ebx
    imul eax, eax, M_NAME
    add rsi, rax
    lea rdi, [q_name]
.c:
    lodsw
    stosw
    test ax, ax
    jnz .c
    pop rdi
    pop rsi
    ret

; -> RAX = free memory in bytes (conventional memory in the UEFI map)
mem_free:
    push rbx
    push rcx
    push rdx
    push rsi
    push r8
    push r9
    push r10
    push r11
    push r12
    mov rcx, 65536
    call alloc_pages
    mov r12, rax
    xor ebx, ebx
    test rax, rax
    jz .r
    mov qword [q_tmp], 65536
    lea rcx, [q_tmp]
    mov rdx, r12
    lea r8, [q_tmp2]
    lea r9, [q_dsize]
    lea r10, [q_dver]
    mov rax, [q_bs]
    mov rax, [rax + 56]         ; GetMemoryMap
    call efi
    test rax, rax
    jnz .f
    mov rsi, r12
    mov rcx, [q_tmp]
    add rcx, rsi
.l:
    cmp rsi, rcx
    jae .f
    cmp dword [rsi], 7          ; conventional
    jne .n
    mov rax, [rsi + 24]
    shl rax, 12
    add rbx, rax
.n:
    add rsi, [q_dsize]
    jmp .l
.f:
    mov rax, r12
    mov rcx, 65536
    call free_pages
.r:
    mov rax, rbx
    pop r12
    pop r11
    pop r10
    pop r9
    pop r8
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; on q_root: the file itself, or its numbered parts -> CF=0 if found
open_parts:
    push rbx
    mov dword [q_nparts], 0
    mov dword [q_split], 0
    mov qword [q_total], 0
    lea r8, [q_name]
    call open_file
    test rax, rax
    jnz .parts
    mov [q_files], rbx
    mov dword [q_nparts], 1
    jmp .sizes
.parts:
    mov dword [q_split], 1
.pl:
    mov eax, [q_nparts]
    cmp eax, MAX_PARTS
    jae .sizes
    call part_name
    lea r8, [q_part]
    call open_file
    test rax, rax
    jnz .sizes
    mov eax, [q_nparts]
    lea rdx, [q_files]
    mov [rdx + rax * 8], rbx
    inc dword [q_nparts]
    jmp .pl
.sizes:
    cmp dword [q_nparts], 0
    je .no
    xor ebx, ebx
.sz:
    cmp ebx, [q_nparts]
    jae .yes
    lea rdx, [q_files]
    mov rcx, [rdx + rbx * 8]
    push rcx
    mov rdx, -1                 ; end of file
    mov rax, [rcx + F_SETPOS]
    call efi
    mov rcx, [rsp]
    lea rdx, [q_tmp]
    mov rax, [rcx + F_GETPOS]
    call efi
    pop rcx
    xor edx, edx
    mov rax, [rcx + F_SETPOS]
    call efi
    mov rax, [q_tmp]
    lea rdx, [q_sizes]
    mov [rdx + rbx * 8], rax
    add [q_total], rax
    inc ebx
    jmp .sz
.yes:
    cmp qword [q_total], 0
    je .empty
    pop rbx
    clc
    ret
.empty:
    call close_parts
.no:
    pop rbx
    stc
    ret

; R8 = UTF-16 path -> RAX = status, RBX = file
open_file:
    mov rcx, [q_root]
    lea rdx, [q_tmp]
    mov r9d, 1                  ; read
    xor r10d, r10d
    mov rax, [rcx + F_OPEN]
    call efi
    mov rbx, [q_tmp]
    ret

; EAX = part number -> q_part = q_name + ".NNN"
part_name:
    push rsi
    push rdi
    push rdx
    push rcx
    lea rsi, [q_name]
    lea rdi, [q_part]
.c:
    movsw
    cmp word [rsi], 0
    jne .c
    mov word [rdi], '.'
    mov ecx, 100
    mov r8d, eax
    xor edx, edx
    div ecx                     ; hundreds
    add eax, '0'
    mov [rdi + 2], ax
    mov eax, edx
    mov cl, 10
    div cl
    movzx edx, ah
    movzx eax, al
    add eax, '0'
    add edx, '0'
    mov [rdi + 4], ax
    mov [rdi + 6], dx
    mov word [rdi + 8], 0
    mov eax, r8d
    pop rcx
    pop rdx
    pop rdi
    pop rsi
    ret

close_parts:
    push rbx
    xor ebx, ebx
.l:
    cmp ebx, [q_nparts]
    jae .r
    lea rdx, [q_files]
    mov rcx, [rdx + rbx * 8]
    mov rax, [rcx + F_CLOSE]
    call efi
    inc ebx
    jmp .l
.r:
    mov dword [q_nparts], 0
    pop rbx
    ret

; The volume the model came from stays open (the dashboard writes there)
close_root:
    mov rcx, [q_root]
    test rcx, rcx
    jz .r
    mov rax, [rcx + F_CLOSE]
    call efi
    mov qword [q_root], 0
.r:
    ret

; ---- reading: every part into q_model, with a progress bar ---------------------------
read_model:
    push rbx
    push r12
    push r13
    push r14
    cmp byte [u_bootui], 0      ; (the loading window has a meter)
    jne .nobar
    PR 'Loading ['              ; the empty bar with its end, then back over it
    mov ecx, 40
.sp:
    mov al, ' '
    call out_c
    loop .sp
    PR {']', 13, 'Loading ['}
.nobar:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [q_t0], rax
    mov r12, [q_model]          ; destination
    xor r13d, r13d              ; bytes read
    mov dword [q_bar], 0
    xor ebx, ebx                ; part
.part:
    cmp ebx, [q_nparts]
    jae .done
    lea rdx, [q_sizes]
    mov r14, [rdx + rbx * 8]    ; left in this part
.chunk:
    test r14, r14
    jz .nextpart
    mov rax, READ_CHUNK
    cmp rax, r14
    jbe .n
    mov rax, r14
.n:
    mov [q_tmp], rax
    lea rdx, [q_files]
    mov rcx, [rdx + rbx * 8]
    lea rdx, [q_tmp]
    mov r8, r12
    mov rax, [rcx + F_READ]
    call efi
    test rax, rax
    jnz .err
    mov rax, [q_tmp]
    test rax, rax
    jz .err
    add r12, rax
    add r13, rax
    sub r14, rax
    cmp byte [u_bootui], 0
    je .hash
    mov rax, r13
    call boot_progress
    jmp .chunk
.hash:
    mov rax, r13                ; bar: 40 marks
    imul rax, rax, 40
    xor edx, edx
    div qword [q_total]
.bar:
    cmp eax, [q_bar]
    jbe .chunk
    push rax
    mov al, '#'
    call out_c
    pop rax
    inc dword [q_bar]
    jmp .bar
.nextpart:
    inc ebx
    jmp .part
.done:
    mov eax, [q_nparts]
    mov [u_nfiles], eax
    call close_parts
    cmp byte [u_bootui], 0
    jne .wl
    PR '] '
    jmp .wt
.wl:
    mov rax, [q_total]          ; the meter: full
    call boot_progress
    PR 'Loaded in '
.wt:
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [q_t0]
    imul rax, rax, 10           ; tenths of a second
    xor edx, edx
    div qword [q_hz]
    mov r12, rax
    call out_dec1
    PR ' s, '
    mov rax, [q_total]          ; MB/s = bytes / 1048576 * 10 / tenths
    shr rax, 20
    imul rax, rax, 10
    mov rcx, r12
    test rcx, rcx
    jnz .div
    inc rcx
.div:
    xor edx, edx
    div rcx
    mov [u_load_mbs], eax
    call out_dec
    PR {' MB/s', 10}
    clc
    jmp .r
.err:
    call close_parts
    call nl
    COLOR C_ERR
    PR 'Read error in '
    lea rsi, [q_name]
    call out_w
    cmp dword [q_split], 0
    je .e1
    PR ' part '
    mov eax, ebx
    call out_3
.e1:
    call nl
    stc
.r:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---- the model on the Mac (AsmOS Netboot), when started from the network -----------
; Finds the best of q_models the Mac has that fits in memory (as pick_model does
; on the stick), says what it is and asks before loading anything.
; -> EAX = 0: none there (or not started from the network); 1: load it (q_net,
; q_total, q_nname set; the stick's model, if any, closed); 2: the user said no.
net_offer:
    push rbx
    push r12
    push r13
    push r15
    mov r15, [q_api]
    cmp qword [r15 + API_NET_SIZE], 0   ; an AsmOS without it
    je .none
    call mem_free
    mov [q_free], rax
    xor ebx, ebx
    mov r12d, -1                ; smallest found: index
    mov r13, -1                 ;   and size
.l:
    cmp ebx, N_MODELS
    jae .nofit
    call net_name
    lea rdi, [q_nname]
    api NET_SIZE
    cmp rax, 0
    jle .n
    cmp rax, r13
    jae .ns
    mov r13, rax
    mov r12d, ebx
.ns:
    mov rcx, rax
    add rcx, FIT_RESERVE
    cmp rcx, [q_free]
    jbe .fit
.n:
    inc ebx
    jmp .l
.nofit:
    cmp r12d, -1
    je .none
    mov ebx, r12d               ; none fits: the smallest, with a warning
    mov rax, r13
    call net_name
    mov [q_nsize], rax
    mov byte [q_nbig], 1
    jmp .ask
.fit:
    mov [q_nsize], rax
.ask:
    call nl0
    COLOR C_TITLE
    PR 'The Mac (AsmOS Netboot) has '
    lea rsi, [q_nname]
    call out_s
    PR ', '
    mov rax, [q_nsize]
    call out_size
    COLOR C_INFO
    cmp byte [q_nbig], 0
    jne .big
    PR ': the best fit for '
    jmp .free
.big:
    COLOR C_ERR
    PR ': it may not fit in '
.free:
    mov rax, [q_free]
    call out_size
    PR {' of free memory.', 10}
    COLOR C_INFO
    cmp byte [q_stick], 0
    je .q
    PR {'This PC',39,'s stick has '}
    lea rsi, [q_name]
    call out_w
    PR ', '
    mov rax, [q_total]
    call out_size
    PR {' (faster to load).', 10}
.q:
    COLOR C_TITLE
    PR 'Load the model from the Mac over the network? Y = yes, N = no'
    cmp byte [q_stick], 0
    je .q2
    PR {', use the stick',39,'s'}
.q2:
    PR ' '
.key:
    api GETKEY
    cmp al, 'y'
    je .yes
    cmp al, 'Y'
    je .yes
    cmp al, 'n'
    je .no
    cmp al, 'N'
    je .no
    cmp al, 27
    je .no
    jmp .key
.yes:
    PR {'yes', 10}
    COLOR C_INFO
    cmp byte [q_stick], 0       ; the stick's model stays unread (its
    je .y2                      ; volume stays open for the dashboard)
    call close_parts
.y2:
    mov byte [q_net], 1
    mov rax, [q_nsize]
    mov [q_total], rax
    mov eax, 1
    jmp .r
.no:
    PR {'no', 10}
    COLOR C_INFO
    mov eax, 2
    jmp .r
.none:
    xor eax, eax
.r:
    pop r15
    pop r13
    pop r12
    pop rbx
    ret

; EBX = candidate -> q_nname = its file name in ASCII (q_models less "\models\")
net_name:
    push rax
    push rsi
    push rdi
    lea rsi, [q_models]
    mov eax, ebx
    imul eax, eax, M_NAME
    add rsi, rax
    add rsi, 16                 ; "\models\" = 8 characters
    lea rdi, [q_nname]
.c:
    lodsw
    stosb
    test ax, ax
    jnz .c
    pop rdi
    pop rsi
    pop rax
    ret

; Reads the model from the Mac into q_model in pieces of NET_CHUNK, with the
; same meter as read_model. CF=1 on failure.
NET_CHUNK equ 16 * 1024 * 1024
read_model_net:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r15, [q_api]
    cmp byte [u_bootui], 0
    jne .nobar
    PR 'Loading ['
    mov ecx, 40
.sp:
    mov al, ' '
    call out_c
    loop .sp
    PR {']', 13, 'Loading ['}
.nobar:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [q_t0], rax
    mov r12, [q_model]
    xor r13d, r13d              ; bytes read
    mov dword [q_bar], 0
.chunk:
    mov r14, [q_total]
    sub r14, r13
    jz .done
    cmp r14, NET_CHUNK
    jbe .n
    mov r14d, NET_CHUNK
.n:
    lea rdi, [q_nname]
    mov rsi, r13
    mov rdx, r14
    mov rcx, r12
    api NET_READ
    test rax, rax
    jnz .err
    add r12, r14
    add r13, r14
    cmp byte [u_bootui], 0
    je .hash
    mov rax, r13
    call boot_progress
    jmp .chunk
.hash:
    mov rax, r13
    imul rax, rax, 40
    xor edx, edx
    div qword [q_total]
.bar:
    cmp eax, [q_bar]
    jbe .chunk
    push rax
    mov al, '#'
    call out_c
    pop rax
    inc dword [q_bar]
    jmp .bar
.done:
    mov dword [u_nfiles], 1
    cmp byte [u_bootui], 0
    jne .wl
    PR '] '
    jmp .wt
.wl:
    mov rax, [q_total]
    call boot_progress
    PR 'Loaded over the network in '
.wt:
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [q_t0]
    imul rax, rax, 10
    xor edx, edx
    div qword [q_hz]
    mov r12, rax
    call out_dec1
    PR ' s, '
    mov rax, [q_total]
    shr rax, 20
    imul rax, rax, 10
    mov rcx, r12
    test rcx, rcx
    jnz .div
    inc rcx
.div:
    xor edx, edx
    div rcx
    mov [u_load_mbs], eax
    call out_dec
    PR {' MB/s', 10}
    clc
    jmp .r
.err:
    call nl
    COLOR C_ERR
    PR 'The Mac stopped sending the model at '
    mov rax, r13
    call out_size
    PR {' (is AsmOS Netboot still running?).', 10}
    stc
.r:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---- worker processors --------------------------------------------------------------
start_aps:
    cmp dword [q_nthreads], 1
    jbe .r
    mov dword [q_apidx], 0
    xor ecx, ecx                ; CreateEvent(0, TPL_CALLBACK, 0, 0, &event)
    mov edx, 8
    xor r8d, r8d
    xor r9d, r9d
    lea r10, [q_event]
    mov rax, [q_bs]
    mov rax, [rax + BS_CREATE_EVENT]
    call efi
    test rax, rax
    jnz .r
    mov rcx, [q_mp]             ; StartupAllAPs(mp, ap_entry, all at once,
    lea rdx, [ap_entry]         ;   event: don't wait, no timeout, 0, NULL)
    xor r8d, r8d
    mov r9, [q_event]
    xor r10d, r10d
    xor r11d, r11d
    mov qword [efi_a7], 0
    mov rax, [rcx + 16]
    call efi
    test rax, rax
    jnz .noap
    mov byte [q_aps_on], 1
.r:
    ret
.noap:
    mov rcx, [q_event]
    mov rax, [q_bs]
    mov rax, [rax + BS_CLOSE_EVENT]
    call efi
    mov qword [q_event], 0
    ret

; Runs on each other processor (RCX = argument): the engine's worker loop,
; until llm_stop
ap_entry:
    sub rsp, 40
    call avx_on
    mov eax, 1
    lock xadd [q_apidx], eax
    inc eax                     ; worker 1, 2, ...
    cmp eax, [q_nthreads]
    jae .r                      ; more processors than wanted
    mov ecx, eax
    call llm_worker
.r:
    add rsp, 40
    ret

; End the workers and wait (2 s at most) for the firmware to see them finish
stop_aps:
    cmp byte [q_aps_on], 0
    je .r
    LLM llm_stop
    mov dword [q_tmp], 2000
.w:
    mov rcx, [q_event]
    mov rax, [q_bs]
    mov rax, [rax + BS_CHECK_EVENT]
    call efi
    test rax, rax
    jz .closed
    mov ecx, 1000
    mov rax, [q_bs]
    mov rax, [rax + BS_STALL]
    call efi
    dec dword [q_tmp]
    jnz .w
.closed:
    mov rcx, [q_event]
    mov rax, [q_bs]
    mov rax, [rax + BS_CLOSE_EVENT]
    call efi
    mov byte [q_aps_on], 0
.r:
    ret

; =============================================================================
;  The chat
; =============================================================================
; q_scr: +0 the message, +LINE_MAX+16 the templated prompt, +60000 token text
TXT_LINE  equ 0
TXT_PROMPT equ LINE_MAX + 16
TXT_TOK   equ 60000

chat:
    push rbx
    push r12
    push r13
    push r14
    mov dword [q_pos], 0
.turn:
    call nl0
    call read_line              ; -> ECX = length
    jc .r
    mov rsi, [q_scr]
    test ecx, ecx
    jz .turn
    cmp byte [rsi], '/'
    jne .msg
    lea rdi, [c_exit]
    call prefix
    je .r
    lea rdi, [c_quit]
    call prefix
    je .r
    lea rdi, [c_reset]
    call prefix
    jne .help
    mov dword [q_pos], 0
    COLOR C_INFO
    PR {'(conversation forgotten)', 10}
    jmp .turn
.help:
    COLOR C_INFO
    PR {'/reset  forget the conversation and start again', 10}
    PR {'/exit   quit', 10}
    PR {'End a line with \ to go on to another line; any key stops an answer.', 10}
    PR {'Add  ctx=N  after qwen.bin for a different context length,', 10}
    PR {'threads=N  to use fewer cores, or  greedy  for repeatable answers.', 10}
    jmp .turn

.msg:                           ; <|im_start|>user\n MESSAGE <|im_end|>\n<|im_start|>assistant\n
    mov r12d, ecx
    mov rdi, [q_scr]
    add rdi, TXT_PROMPT
    mov rbx, rdi
    lea rsi, [s_user]
    call strcpy
    mov rsi, [q_scr]
    mov ecx, r12d
    rep movsb
    lea rsi, [s_asst]
    call strcpy
    mov rdx, rdi
    sub rdx, rbx                ; length
    mov rcx, rbx
    mov r8, [q_toks]
    mov r9d, [q_ctx]
    sub r9d, [q_pos]
    LLM llm_tokenize
    mov r13d, eax               ; prompt tokens
    mov eax, [q_pos]
    add eax, r13d
    add eax, 4                  ; room for an answer's end
    cmp eax, [q_ctx]
    jb .fits
    COLOR C_ERR
    PR {'The conversation is too long for the context: /reset to start again.', 10}
    jmp .turn
.fits:
    COLOR C_INFO                ; thinking about the prompt
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [q_t0], rax
    xor ebx, ebx
.pe:
    cmp ebx, r13d
    jae .ped
    mov rax, [q_toks]
    mov ecx, [rax + rbx * 4]
    mov edx, [q_pos]
    lea eax, [ebx + 1]          ; only the last prompt token needs logits
    cmp eax, r13d
    setb byte [ev_nologits]
    LLM llm_eval
    mov byte [ev_nologits], 0
    test rax, rax
    jz .full
    mov [q_logits], rax
    inc dword [q_pos]
    inc ebx
    jmp .pe
.ped:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [q_t1], rax             ; generation starts
    COLOR C_TEXT
    mov dword [q_code], 0
    mov dword [q_bt], 0
    mov dword [q_utf], 0
    xor r14d, r14d              ; tokens generated
    mov byte [q_stopped], 0
.gen:
    mov eax, [q_pos]
    add eax, 2
    cmp eax, [q_ctx]
    jae .gfull
    mov rcx, [q_logits]
    mov edx, [q_pos]
    lea r8, [q_sp]
    LLM llm_sample
    mov ebx, eax
    mov ecx, eax
    LLM llm_is_eog
    test eax, eax
    jnz .gend
    mov ecx, ebx                ; show it
    mov rdx, [q_scr]
    add rdx, TXT_TOK
    LLM llm_token_str
    mov rsi, [q_scr]
    add rsi, TXT_TOK
    mov ecx, eax
.show:
    test ecx, ecx
    jz .shown
    lodsb
    call out_tok
    dec ecx
    jmp .show
.shown:
    mov ecx, ebx
    mov edx, [q_pos]
    LLM llm_eval
    test rax, rax
    jz .gfull
    mov [q_logits], rax
    inc dword [q_pos]
    inc r14d
    api KEY                     ; a key stops the answer
    test rax, rax
    jz .gen
    mov byte [q_stopped], 1
    jmp .gend
.gfull:
    mov byte [q_stopped], 2
.gend:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [q_t2], rax
    ; close the turn in the model's memory: <|im_end|>\n
    mov eax, [q_pos]
    add eax, 2
    cmp eax, [q_ctx]
    ja .stats
    mov ecx, [q_imend]
    mov edx, [q_pos]
    LLM llm_eval
    inc dword [q_pos]
    mov ecx, [q_nltok]
    mov edx, [q_pos]
    LLM llm_eval
    inc dword [q_pos]
.stats:
    call nl0
    COLOR C_INFO
    cmp byte [q_stopped], 1
    jne .st1
    PR '(stopped) '
.st1:
    cmp byte [q_stopped], 2
    jne .st2
    PR '(context full: /reset to start again) '
.st2:
    PR '['
    mov eax, r13d
    call out_dec
    PR ' prompt tokens at '
    mov eax, r13d
    mov rcx, [q_t1]
    sub rcx, [q_t0]
    call rate
    PR ' tok/s, '
    mov eax, r14d
    call out_dec
    PR ' generated at '
    mov eax, r14d
    mov rcx, [q_t2]
    sub rcx, [q_t1]
    call rate
    PR ' tok/s, '
    mov eax, [q_pos]
    call out_dec
    PR '/'
    mov eax, [q_ctx]
    call out_dec
    PR {' context]', 10}
    jmp .turn
.full:
    COLOR C_ERR
    PR {'The context is full: /reset to start again.', 10}
    jmp .turn
.r:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; EAX = tokens, RCX = ticks -> print tokens per second with one decimal
rate:
    test rcx, rcx
    jz .z
    mov eax, eax
    imul rax, [q_hz]
    imul rax, rax, 10
    xor edx, edx
    div rcx
    jmp out_dec1
.z:
    xor eax, eax
    jmp out_dec1

; RSI = zero-terminated, RDI = destination -> RDI past the copy (no zero)
strcpy:
    lodsb
    test al, al
    jz .r
    stosb
    jmp strcpy
.r:
    ret

; Read the user's message into q_scr -> ECX = length, CF=1 never (kept for /exit)
read_line:
    push rbx
    push rdi
    COLOR C_USER
    PR '> '
    mov rdi, [q_scr]
    xor ebx, ebx
.k:
    api GETKEY
    cmp eax, 10
    je .enter
    cmp eax, 8
    je .bs
    cmp eax, 32
    jb .k
    cmp eax, 126
    ja .k
    cmp ebx, LINE_MAX - 2
    jae .k
    mov [rdi + rbx], al
    inc ebx
    call out_c
    jmp .k
.bs:
    test ebx, ebx
    jz .k
    dec ebx
    cmp byte [rdi + rbx], 10    ; can't go back up a line
    je .k
    cmp dword [q_col], 0
    je .k
    push rdi
    mov edi, 8
    api PUTC
    pop rdi
    dec dword [q_col]
    jmp .k
.enter:
    test ebx, ebx               ; a line ending in \ goes on
    jz .done
    cmp byte [rdi + rbx - 1], '\'
    jne .done
    mov byte [rdi + rbx - 1], 10
    call nl
    PR '  '
    jmp .k
.done:
    call nl
    mov ecx, ebx
    pop rdi
    pop rbx
    clc
    ret

; ---- the answer's text: UTF-8 to what the console can show, code in colour -----------
; AL = one byte of a token's text
out_tok:
    push rax
    push rcx
    movzx eax, al
    cmp dword [q_utf], 0        ; inside a multi-byte character?
    je .first
    mov ecx, [q_cp]
    shl ecx, 6
    and eax, 0x3F
    or ecx, eax
    mov [q_cp], ecx
    dec dword [q_utf]
    jnz .r
    mov eax, ecx
    call show_cp
    jmp .r
.first:
    cmp eax, 0x80
    jb .ascii
    cmp eax, 0xC0
    jb .r                       ; stray continuation byte
    mov ecx, 1
    and eax, 0x1F
    cmp byte [rsp + 8], 0xE0
    jb .lead
    mov ecx, 2
    and eax, 0x0F
    cmp byte [rsp + 8], 0xF0
    jb .lead
    mov ecx, 3
    and eax, 0x07
.lead:
    mov [q_utf], ecx
    mov [q_cp], eax
    jmp .r
.ascii:
    call show_ascii
.r:
    pop rcx
    pop rax
    ret

; EAX = code point outside ASCII: a few look-alikes, '?' for the rest
show_cp:
    push rsi
    lea rsi, [cp_map]
.l:
    mov ecx, [rsi]
    test ecx, ecx
    jz .unk
    cmp ecx, eax
    je .hit
    add rsi, 8
    jmp .l
.hit:
    add rsi, 4
.s:
    lodsb
    test al, al
    jz .r
    call show_ascii
    jmp .s
.unk:
    mov al, '?'
    call show_ascii
.r:
    pop rsi
    ret

; AL = ASCII: tabs to spaces; ``` at the start of a line switches code colour
show_ascii:
    push rax
    push rcx
    push rdi
    cmp al, 9
    je .tab
    cmp al, 10
    je .nl
    cmp al, 13
    je .r
    cmp al, 32
    jb .r
    cmp al, '`'
    jne .other
    mov ecx, [q_bt]
    cmp ecx, -1
    je .print
    inc ecx
    mov [q_bt], ecx
    cmp ecx, 3
    jne .print
    xor dword [q_code], 1
    mov dword [q_bt], -1
    call out_c
    mov edi, C_TEXT
    cmp dword [q_code], 0
    je .col
    mov edi, C_CODE
.col:
    api COLOR
    jmp .r
.other:
    mov dword [q_bt], -1
.print:
    call out_c
    jmp .r
.nl:
    mov dword [q_bt], 0
    call out_c
    jmp .r
.tab:
    mov dword [q_bt], -1
.t:
    mov al, ' '
    call out_c
    test dword [q_col], 3
    jnz .t
.r:
    pop rdi
    pop rcx
    pop rax
    ret

; ---- console output, keeping track of the column --------------------------------------
out_c:                          ; AL
    cmp byte [u_bootui], 0      ; into the loading window instead
    jne boot_putc
    push rax
    push rdi
    movzx edi, al
    api PUTC
    cmp al, 10
    je .nl
    cmp al, 13
    je .nl
    inc dword [q_col]
    mov eax, [q_col]
    cmp eax, [q_cols]
    jb .r
.nl:
    mov dword [q_col], 0
.r:
    pop rdi
    pop rax
    ret

out_s:                          ; RSI = zero-terminated
    push rsi
    push rax
.l:
    lodsb
    test al, al
    jz .r
    call out_c
    jmp .l
.r:
    pop rax
    pop rsi
    ret

out_w:                          ; RSI = UTF-16 path
    push rsi
    push rax
.l:
    lodsw
    test ax, ax
    jz .r
    call out_c
    jmp .l
.r:
    pop rax
    pop rsi
    ret

nl:
    push rax
    mov al, 10
    call out_c
    pop rax
    ret

nl0:                            ; a new line unless at the start of one
    cmp dword [q_col], 0
    jne nl
    ret

out_dec:                        ; RAX unsigned
    push rax
    push rcx
    push rdx
    push rsi
    lea rsi, [q_num + 23]
    mov byte [rsi], 0
    mov ecx, 10
.l:
    xor edx, edx
    div rcx
    add dl, '0'
    dec rsi
    mov [rsi], dl
    test rax, rax
    jnz .l
    call out_s
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

out_dec1:                       ; RAX = tenths -> "12.3"
    push rax
    push rcx
    push rdx
    xor edx, edx
    mov ecx, 10
    div rcx
    call out_dec
    mov al, '.'
    call out_c
    mov eax, edx
    call out_dec
    pop rdx
    pop rcx
    pop rax
    ret

out_3:                          ; EAX -> 3 digits
    push rax
    push rcx
    push rdx
    mov ecx, 100
    xor edx, edx
    div ecx
    add al, '0'
    call out_c
    mov eax, edx
    mov cl, 10
    div cl
    push rax
    add al, '0'
    call out_c
    pop rax
    mov al, ah
    add al, '0'
    call out_c
    pop rdx
    pop rcx
    pop rax
    ret

out_size:                       ; RAX = bytes -> "512 MB" or "17.3 GB"
    push rax
    push rdx
    push rcx
    cmp rax, 1 << 30
    jae .gb
    shr rax, 20
    call out_dec
    PR ' MB'
    jmp .r
.gb:
    mov rcx, (1 << 30) / 10     ; tenths of a GB
    xor edx, edx
    div rcx
    call out_dec1
    PR ' GB'
.r:
    pop rcx
    pop rdx
    pop rax
    ret

; =============================================================================
;  Data (no absolute addresses: the program is loaded anywhere)
; =============================================================================
q_api       dq 0
q_args      dq 0
q_bs        dq 0
q_st        dq 0
q_mp        dq 0
q_root      dq 0
q_event     dq 0
q_hz        dq 0
q_t0        dq 0
q_t1        dq 0
q_t2        dq 0
q_tmp       dq 0
q_tmp2      dq 0
efi_a7      dq 0
q_total     dq 0
q_model     dq 0
q_work      dq 0
q_worksz    dq 0
q_scr       dq 0
q_toks      dq 0
q_logits    dq 0
q_cols      dd 80
q_col       dd 0
q_cpu1c     dd 0
q_ctx       dd 0
q_want      dd 0
q_nthreads  dd 1
q_nworkers  dd 0
q_apidx     dd 0
q_nparts    dd 0
q_split     dd 0
q_bar       dd 0
q_pos       dd 0
q_imend     dd 0
q_nltok     dd 0
q_code      dd 0
q_bt        dd 0
q_utf       dd 0
q_cp        dd 0
q_aps_on    db 0
q_stopped   db 0
            align 4
q_sp        dd 0.7              ; temperature   (Qwen's recommended settings)
            dd 0.8              ; top-p
            dd 1.05             ; repetition penalty
            dd 20               ; top-k
            dd 64               ; over the last 64 tokens
q_num       times 24 db 0
q_files     times MAX_PARTS dq 0
q_sizes     times MAX_PARTS dq 0
q_name      times 260 dw 0
q_part      times 270 dw 0

w_default   dw __utf16__('\models\qwen3coder.gguf'), 0
M_NAME      equ 64              ; bytes per name below
N_MODELS    equ 4
q_models:                       ; best first (see pick_model)
%macro MNAME 1
%%s: dw __utf16__(%1), 0
    times M_NAME - ($ - %%s) db 0
%endmacro
    MNAME '\models\qwen3coder-q6k.gguf'
    MNAME '\models\qwen3coder-q4k.gguf'
    MNAME '\models\qwen3coder-q3k.gguf'
    MNAME '\models\qwen3coder.gguf'
q_auto      db 0
q_stick     db 0                ; a model was found on the stick
q_net       db 0                ; the model comes from the Mac
q_nbig      db 0                ; the Mac's model may not fit
q_nname     times 64 db 0       ; its name, e.g. qwen3coder-q3k.gguf
align 8
q_nsize     dq 0
align 8
q_free      dq 0
q_dsize     dq 0
q_dver      dq 0
s_imend     db '<|im_end|>', 0
s_nl        db 10, 0
s_user      db '<|im_start|>user', 10, 0
s_asst      db '<|im_end|>', 10, '<|im_start|>assistant', 10, 0
a_ctx       db 'ctx=', 0
a_threads   db 'threads=', 0
a_greedy    db 'greedy', 0
a_classic   db 'classic', 0
q_classic   db 0
c_exit      db '/exit', 0
c_quit      db '/quit', 0
c_reset     db '/reset', 0

            align 4
cp_map      dd 0x2018
            db "'", 0, 0, 0
            dd 0x2019
            db "'", 0, 0, 0
            dd 0x201C
            db '"', 0, 0, 0
            dd 0x201D
            db '"', 0, 0, 0
            dd 0x2013
            db '-', 0, 0, 0
            dd 0x2014
            db '--', 0, 0
            dd 0x2026
            db '...', 0
            dd 0x00A0
            db ' ', 0, 0, 0
            dd 0x2192
            db '->', 0, 0
            dd 0x2190
            db '<-', 0, 0
            dd 0x2022
            db '*', 0, 0, 0
            dd 0x00D7
            db 'x', 0, 0, 0
            dd 0x2264
            db '<=', 0, 0
            dd 0x2265
            db '>=', 0, 0
            dd 0x2260
            db '!=', 0, 0
            dd 0x2713
            db 'v', 0, 0, 0
            dd 0x00B0
            db 'o', 0, 0, 0
            dd 0
            dd 0

guid_sfs:   GUID 0x964e5b22, 0x6459, 0x11d2, 0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b
guid_mp:    GUID 0x3fdda605, 0xa76e, 0x4f46, 0xad, 0x29, 0x12, 0xf4, 0x53, 0x1b, 0x3d, 0x08

%include "qwen_ui.inc"
%include "qwen_hw.inc"
            align 64
%include "llm.inc"
