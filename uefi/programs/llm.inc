; =============================================================================
;  llm.inc - a language-model inference engine in x86-64 assembly
;
;  Runs Qwen-family models stored as GGUF files (llama.cpp's format):
;  qwen3moe (Qwen3-Coder-30B-A3B, Qwen3-30B-A3B), and the dense qwen3 and
;  qwen2 (Qwen2.5-Coder) architectures. Weights may be Q3_K, Q4_K, Q6_K or
;  F32 (norms and the expert router); the token embedding may also be F16.
;  Needs AVX2, FMA and F16C.
;
;  It is shared by the AsmOS program qwen.asm and by the Linux test harness
;  in tools/llmtest (assembled with -DELF), so it uses no operating-system
;  service: the caller loads the model file into memory, gives the engine a
;  block of working memory, and starts the worker threads.
;
;  Every public function follows the Microsoft x64 calling convention
;  (arguments in RCX, RDX, R8, R9; RBX, RBP, RSI, RDI, R12-R15 and XMM6-15
;  kept), the one UEFI uses.
;
;    llm_open(base, size, n_ctx)     parse the GGUF file at base -> RAX = bytes
;                                    of working memory needed, or < 0 (error)
;    llm_setup(work, n_threads)      build the tokenizer, lay out the memory
;    llm_worker(index)               each extra thread runs this; it returns
;                                    after llm_stop
;    llm_close_workers()             after starting them: wait (about a
;                                    second at most) -> RAX = workers running
;    llm_stop()                      ends the workers
;    llm_tokenize(text, len, out, max)  -> RAX = token count (special tokens
;                                    such as <|im_start|> are recognised)
;    llm_eval(token, pos)            run the model -> RAX = logits (float
;                                    [n_vocab]), 0 if pos is out of range
;    llm_sample(logits, n_pos, params)  -> RAX = token (params: see SP_*)
;    llm_token_str(id, out)          -> RAX = length of the token's text
;    llm_token_id(str, len)          -> RAX = id, or -1
;    llm_is_eog(id)                  -> RAX = 1 for end-of-turn tokens
;    llm_get(which)                  -> RAX = a model value (LG_*)
;    llm_errstr(code)                -> RAX = message for an error code
;    llm_seed(value), llm_set_mwait(on), llm_debug(buffer)
;
;  How generation works: every token reads the attention weights of all
;  layers and the 8 (of 128) experts the router picks, so memory bandwidth
;  sets the speed. Matrix rows are dotted with the activations quantised to
;  8 bits (llama.cpp's Q8_K layout), using VPMADDUBSW / VPMADDWD; rows are
;  shared out among the threads in chunks.
; =============================================================================

%macro CODE 0
%ifdef ELF
    section .text
%endif
%endmacro
%macro DATA 0
%ifdef ELF
    section .data
%endif
%endmacro
%macro EXPORT 1
%ifdef ELF
    global %1
%endif
%endmacro

; ---- error codes ----------------------------------------------------------------
E_MAGIC     equ -1
E_VERSION   equ -2
E_ARCH      equ -3
E_MISSING   equ -4
E_TYPE      equ -5
E_BAD       equ -6
E_HEADDIM   equ -7
E_LAYERS    equ -8
E_SHAPE     equ -9

; ---- llm_get ----------------------------------------------------------------------
LG_VOCAB    equ 0
LG_LAYERS   equ 1
LG_CTX      equ 2
LG_EMBD     equ 3
LG_EOS      equ 4
LG_ARCH     equ 5           ; 1 qwen3moe, 2 qwen3, 3 qwen2
LG_EXPERTS  equ 6
LG_EXPUSED  equ 7
LG_HEADS    equ 8
LG_KVHEADS  equ 9
LG_CTXTRAIN equ 10
LG_WORKERS  equ 11
LG_WTYPE    equ 12          ; the token embedding's GGUF type (11 Q3_K, 12 Q4_K, ...)

; ---- sampling parameters (llm_sample's third argument) ----------------------------
SP_TEMP     equ 0           ; float, 0 = always the most likely token
SP_TOPP     equ 4           ; float
SP_REPPEN   equ 8           ; float, 1.0 = off
SP_TOPK     equ 12          ; dword, at most 64
SP_REPLAST  equ 16          ; dword, how many recent tokens are penalised

; ---- limits -------------------------------------------------------------------------
MAX_LAYERS  equ 96
MAX_EXPUSED equ 8
MAX_TASKS   equ 24
MAX_SPECIAL equ 256
CHUNK       equ 16          ; matrix rows per work item
BPE_MAX     equ 4096        ; bytes per piece the BPE handles at once

; ---- per-layer tensor slots ---------------------------------------------------------
S_ATTN_NORM equ 0
S_Q         equ 1
S_K         equ 2
S_V         equ 3
S_O         equ 4
S_QNORM     equ 5
S_KNORM     equ 6
S_QB        equ 7
S_KB        equ 8
S_VB        equ 9
S_FFN_NORM  equ 10
S_ROUTER    equ 11
S_GATE_E    equ 12
S_UP_E      equ 13
S_DOWN_E    equ 14
S_GATE      equ 15
S_UP        equ 16
S_DOWN      equ 17
N_SLOTS     equ 18
; slot: +0 data, +8 bytes per row, +16 ne0 (row length), +20 ne1 (rows),
;       +24 type, +28 ne2 (experts)
SLOT        equ 32
LAYER_BYTES equ N_SLOTS * SLOT

; matrix-vector task: +0 matrix, +8 bytes per row, +16 activations, +24 out,
; +32 kernel, +40 rows, +44 columns, +48 first item, +52 end item
T_W         equ 0
T_RB        equ 8
T_ACT       equ 16
T_Y         equ 24
T_KERN      equ 32
T_ROWS      equ 40
T_COLS      equ 44
T_START     equ 48
T_END       equ 52
TASK        equ 64

GT_F32      equ 0
GT_F16      equ 1
GT_Q3_K     equ 11
GT_Q4_K     equ 12
GT_Q6_K     equ 14

%macro PROLOG 0
    push rbx
    push rbp
    push rsi
    push rdi
    push r12
    push r13
    push r14
    push r15
    sub rsp, 168
    vmovdqu [rsp], xmm6
    vmovdqu [rsp + 16], xmm7
    vmovdqu [rsp + 32], xmm8
    vmovdqu [rsp + 48], xmm9
    vmovdqu [rsp + 64], xmm10
    vmovdqu [rsp + 80], xmm11
    vmovdqu [rsp + 96], xmm12
    vmovdqu [rsp + 112], xmm13
    vmovdqu [rsp + 128], xmm14
    vmovdqu [rsp + 144], xmm15
    cld
%endmacro
%macro EPILOG 0
    vmovdqu xmm6, [rsp]
    vmovdqu xmm7, [rsp + 16]
    vmovdqu xmm8, [rsp + 32]
    vmovdqu xmm9, [rsp + 48]
    vmovdqu xmm10, [rsp + 64]
    vmovdqu xmm11, [rsp + 80]
    vmovdqu xmm12, [rsp + 96]
    vmovdqu xmm13, [rsp + 112]
    vmovdqu xmm14, [rsp + 128]
    vmovdqu xmm15, [rsp + 144]
    add rsp, 168
    pop r15
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbp
    pop rbx
    vzeroupper
%endmacro

; horizontal sum of the 8 floats in a YMM register -> XMM0 (uses XMM1)
%macro HSUM 1
    vextractf128 xmm1, ymm%1, 1
    vaddps xmm0, xmm1, xmm%1
    vmovhlps xmm1, xmm0, xmm0
    vaddps xmm0, xmm0, xmm1
    vmovshdup xmm1, xmm0
    vaddss xmm0, xmm0, xmm1
%endmacro

CODE

; =============================================================================
;  Opening a GGUF file
; =============================================================================
EXPORT llm_open
llm_open:
    PROLOG
    mov [g_model], rcx
    mov [g_msize], rdx
    lea rax, [rcx + rdx]
    mov [g_mend], rax
    test r8d, r8d
    jnz .ctx
    mov r8d, 4096
.ctx:
    mov [g_nctx], r8d
    lea rdi, [g_hp]             ; clear the model values
    xor eax, eax
    mov ecx, HP_SIZE / 4
    rep stosd
    lea rdi, [g_gslots]
    mov ecx, (3 * SLOT + MAX_LAYERS * LAYER_BYTES) / 4
    rep stosd
    mov qword [g_align], 32
    mov qword [g_toks], 0
    mov qword [g_merges], 0
    mov qword [g_ttype], 0
    mov dword [g_eos], -1
    mov dword [g_arch], 0
    mov rsi, [g_model]
    cmp qword [g_msize], 32
    jb .bad
    mov rax, E_MAGIC
    cmp dword [rsi], 'GGUF'
    jne .ret
    mov rax, E_VERSION
    mov ecx, [rsi + 4]
    cmp ecx, 2
    jb .ret
    cmp ecx, 3
    ja .ret
    mov rax, [rsi + 8]
    mov [g_ntensors], rax
    mov r12, [rsi + 16]         ; key/value pairs
    add rsi, 24
.kv:
    test r12, r12
    jz .kvdone
    call gg_str                 ; key -> RAX, RDX
    jc .bad
    mov r13, rax
    mov r14, rdx
    lea rax, [rsi + 4]
    cmp rax, [g_mend]
    ja .bad
    mov ebx, [rsi]              ; value type
    add rsi, 4
    call gg_key                 ; use the value if it is one we want
    call gg_skip
    jc .bad
    dec r12
    jmp .kv
.kvdone:
    ; architecture
    mov rax, E_ARCH
    cmp dword [g_arch], 0
    je .ret
    ; tensor list
    mov r12, [g_ntensors]
.ti:
    test r12, r12
    jz .tidone
    call gg_str                 ; name
    jc .bad
    mov r13, rax
    mov r14, rdx
    lea rax, [rsi + 4]
    cmp rax, [g_mend]
    ja .bad
    mov ecx, [rsi]              ; dimensions
    add rsi, 4
    cmp ecx, 4
    ja .bad
    lea rax, [rsi + rcx * 8 + 12]
    cmp rax, [g_mend]
    ja .bad
    mov qword [ti_ne], 1
    mov qword [ti_ne + 8], 1
    mov qword [ti_ne + 16], 1
    lea rdi, [ti_ne]
    xor edx, edx
.dims:
    cmp edx, ecx
    jae .dimsd
    mov rax, [rsi]
    cmp edx, 3
    jae .dimn
    mov [rdi + rdx * 8], rax
.dimn:
    add rsi, 8
    inc edx
    jmp .dims
.dimsd:
    mov eax, [rsi]
    mov [ti_type], eax
    mov rax, [rsi + 4]
    mov [ti_off], rax
    add rsi, 12
    call tensor_slot            ; R13/R14 name -> RDI slot, or 0
    test rdi, rdi
    jz .tinext
    mov rax, [ti_off]
    mov [rdi], rax
    mov rax, [ti_ne]
    mov [rdi + 16], eax
    mov rax, [ti_ne + 8]
    mov [rdi + 20], eax
    mov rax, [ti_ne + 16]
    mov [rdi + 28], eax
    mov eax, [ti_type]
    mov [rdi + 24], eax
    mov ecx, [rdi + 16]
    call row_bytes              ; EAX type, ECX elements -> RAX
    mov [rdi + 8], rax
.tinext:
    dec r12
    jmp .ti
.tidone:
    ; tensor data starts at the next multiple of the alignment
    mov rax, rsi
    sub rax, [g_model]
    mov rcx, [g_align]
    test rcx, rcx
    jnz .al
    mov ecx, 32
.al:
    add rax, rcx
    dec rax
    xor edx, edx
    div rcx
    imul rax, rcx
    add rax, [g_model]
    mov [g_data], rax
    ; slot offsets -> addresses (and check they lie inside the file)
    lea rdi, [g_gslots]
    mov ecx, 3 + MAX_LAYERS * N_SLOTS
.fix:
    cmp dword [rdi + 16], 0
    je .fnext
    mov rax, [rdi]
    add rax, [g_data]
    mov [rdi], rax
    mov r8, [rdi + 8]           ; bytes = row bytes * rows * experts
    mov r9d, [rdi + 20]
    imul r8, r9
    mov r9d, [rdi + 28]
    imul r8, r9
    add rax, r8
    cmp rax, [g_mend]
    ja .bad
.fnext:
    add rdi, SLOT
    dec ecx
    jnz .fix
    call check_model            ; -> RAX = 0 or an error
    test rax, rax
    jnz .ret
    call plan_memory            ; -> RAX = working memory
    jmp .ret
.bad:
    mov rax, E_BAD
.ret:
    EPILOG
    ret

; RSI = string (u64 length + bytes) -> RAX = bytes, RDX = length, RSI past it
; CF = 1 if it runs past the end of the file
gg_str:
    lea rax, [rsi + 8]
    cmp rax, [g_mend]
    ja .bad
    mov rdx, [rsi]
    mov rax, [g_mend]
    sub rax, rsi
    sub rax, 8
    cmp rdx, rax
    ja .bad
    lea rax, [rsi + 8]
    lea rsi, [rax + rdx]
    clc
    ret
.bad:
    stc
    ret

; EBX = value type, RSI = value -> RSI past it (CF = 1 on a bad file)
gg_skip:
    cmp ebx, 8
    je .str
    cmp ebx, 9
    je .arr
    call type_size
    test eax, eax
    jz .bad
    add rsi, rax
    cmp rsi, [g_mend]
    ja .bad
    clc
    ret
.str:
    call gg_str
    ret
.arr:
    lea rax, [rsi + 12]
    cmp rax, [g_mend]
    ja .bad
    push rbx
    push rcx
    mov ebx, [rsi]
    mov rcx, [rsi + 4]
    add rsi, 12
    cmp ebx, 8
    je .astr
    cmp ebx, 9
    je .aarr
    call type_size
    test eax, eax
    jz .abad
    mul rcx
    jc .abad
    mov rdx, [g_mend]
    sub rdx, rsi
    cmp rax, rdx
    ja .abad
    add rsi, rax
    jmp .aok
.astr:
    test rcx, rcx
    jz .aok
    push rdx
    call gg_str
    pop rdx
    jc .abad
    dec rcx
    jmp .astr
.aarr:
    test rcx, rcx
    jz .aok
    call gg_skip
    jc .abad
    dec rcx
    jmp .aarr
.aok:
    pop rcx
    pop rbx
    clc
    ret
.abad:
    pop rcx
    pop rbx
.bad:
    stc
    ret

type_size:                      ; EBX = scalar type -> EAX = bytes (0 = unknown)
    xor eax, eax
    cmp ebx, 12
    ja .r
    push rbx
    lea rax, [gg_sizes]
    movzx eax, byte [rax + rbx]
    pop rbx
.r:
    ret

; EBX = type, RSI = value -> RAX (integer value)
gg_int:
    cmp ebx, 0
    je .u8
    cmp ebx, 1
    je .i8
    cmp ebx, 7
    je .u8
    cmp ebx, 2
    je .u16
    cmp ebx, 3
    je .i16
    cmp ebx, 4
    je .u32
    cmp ebx, 5
    je .i32
    cmp ebx, 10
    je .u64
    cmp ebx, 11
    je .u64
    xor eax, eax
    ret
.u8:
    movzx eax, byte [rsi]
    ret
.i8:
    movsx rax, byte [rsi]
    ret
.u16:
    movzx eax, word [rsi]
    ret
.i16:
    movsx rax, word [rsi]
    ret
.u32:
    mov eax, [rsi]
    ret
.i32:
    movsxd rax, dword [rsi]
    ret
.u64:
    mov rax, [rsi]
    ret

; EBX = type, RSI = value -> XMM0 (float)
gg_flt:
    cmp ebx, 6
    je .f32
    cmp ebx, 12
    je .f64
    call gg_int
    vcvtsi2ss xmm0, xmm0, rax
    ret
.f32:
    vmovss xmm0, [rsi]
    ret
.f64:
    vcvtsd2ss xmm0, xmm0, [rsi]
    ret

; R13/R14 = key, EBX = type, RSI = value: remember the values we use
gg_key:
    push rsi
    push rdi
    push rcx
    lea rdi, [k_arch]
    call key_is
    jne .n1
    cmp ebx, 8
    jne .r
    mov rdx, [rsi]
    lea rcx, [rsi + 8]
    lea rdi, [k_qwen3moe]
    call str_is
    mov eax, 1
    je .setarch
    lea rdi, [k_qwen3]
    call str_is
    mov eax, 2
    je .setarch
    lea rdi, [k_qwen2]
    call str_is
    mov eax, 3
    jne .r
.setarch:
    mov [g_arch], eax
    jmp .r
.n1:
    lea rdi, [k_align]
    call key_is
    jne .n2
    call gg_int
    mov [g_align], rax
    jmp .r
.n2:
    lea rdi, [k_tokens]
    call key_is
    jne .n3
    cmp ebx, 9
    jne .r
    cmp dword [rsi], 8
    jne .r
    mov rax, [rsi + 4]
    mov [g_ntok], rax
    lea rax, [rsi + 12]
    mov [g_toks], rax
    jmp .r
.n3:
    lea rdi, [k_merges]
    call key_is
    jne .n4
    cmp ebx, 9
    jne .r
    cmp dword [rsi], 8
    jne .r
    mov rax, [rsi + 4]
    mov [g_nmerges], rax
    lea rax, [rsi + 12]
    mov [g_merges], rax
    jmp .r
.n4:
    lea rdi, [k_ttype]
    call key_is
    jne .n5
    cmp ebx, 9
    jne .r
    mov eax, [rsi]
    cmp eax, 4
    je .tt
    cmp eax, 5
    jne .r
.tt:
    lea rax, [rsi + 12]
    mov [g_ttype], rax
    jmp .r
.n5:
    lea rdi, [k_eos]
    call key_is
    jne .n6
    call gg_int
    mov [g_eos], eax
    jmp .r
.n6:
    ; "<arch>.<name>": compare what follows the first dot with the table
    xor ecx, ecx
.dot:
    cmp rcx, r14
    jae .r
    cmp byte [r13 + rcx], '.'
    je .rest
    inc rcx
    jmp .dot
.rest:
    lea rax, [r13 + rcx + 1]    ; rest of the key
    mov rdx, r14
    sub rdx, rcx
    dec rdx
    push r13
    push r14
    mov r13, rax
    mov r14, rdx
    lea rdi, [hp_keys]
.hk:
    movzx eax, byte [rdi + 3]   ; name length, 0 = end
    test eax, eax
    jz .hkd
    push rdi
    add rdi, 4
    call key_is_n               ; EAX = length
    pop rdi
    je .hkfound
    movzx eax, byte [rdi + 3]
    lea rdi, [rdi + rax + 4]
    jmp .hk
.hkfound:
    movzx ecx, word [rdi]       ; offset in g_hp
    lea rax, [g_hp]
    add rcx, rax
    cmp byte [rdi + 2], 1
    je .hkf
    push rcx
    call gg_int
    pop rcx
    mov [rcx], eax
    jmp .hkd
.hkf:
    push rcx
    call gg_flt
    pop rcx
    vmovss [rcx], xmm0
.hkd:
    pop r14
    pop r13
.r:
    pop rcx
    pop rdi
    pop rsi
    ret

; ZF = 1 if the key R13/R14 equals the zero-terminated string at RDI
key_is:
    push rsi
    push rdi
    push rcx
    xor ecx, ecx
.l:
    mov al, [rdi + rcx]
    test al, al
    jz .end
    cmp rcx, r14
    jae .ne
    cmp al, [r13 + rcx]
    jne .ne
    inc rcx
    jmp .l
.end:
    cmp rcx, r14
    jmp .r
.ne:
    or ecx, 1                   ; ZF = 0
    test ecx, ecx
.r:
    pop rcx
    pop rdi
    pop rsi
    ret

; ZF = 1 if R13/R14 equals the EAX bytes at RDI
key_is_n:
    cmp rax, r14
    jne .r
    push rsi
    push rdi
    push rcx
    mov rsi, r13
    mov rcx, rax
    repe cmpsb
    pop rcx
    pop rdi
    pop rsi
.r:
    ret

; ZF = 1 if the string RCX/RDX equals the zero-terminated string at RDI
str_is:
    push r13
    push r14
    mov r13, rcx
    mov r14, rdx
    call key_is
    pop r14
    pop r13
    ret

; EAX = tensor type, ECX = row length -> RAX = bytes per row (0 = unknown)
row_bytes:
    cmp eax, GT_F32
    je .f32
    cmp eax, GT_F16
    je .f16
    cmp eax, GT_Q4_K
    je .q4k
    cmp eax, GT_Q6_K
    je .q6k
    cmp eax, GT_Q3_K
    je .q3k
    xor eax, eax
    ret
.q3k:
    mov eax, ecx
    shr eax, 8
    imul eax, eax, 110
    ret
.f32:
    lea rax, [rcx * 4]
    ret
.f16:
    lea rax, [rcx * 2]
    ret
.q4k:
    mov eax, ecx
    shr eax, 8
    imul eax, eax, 144
    ret
.q6k:
    mov eax, ecx
    shr eax, 8
    imul eax, eax, 210
    ret

; R13/R14 = tensor name -> RDI = its slot, or 0 if it is not one we use
tensor_slot:
    push rax
    push rcx
    push rdx
    lea rdi, [k_tokemb]
    call key_is
    jne .t1
    lea rdi, [g_gslots]
    jmp .r
.t1:
    lea rdi, [k_outnorm]
    call key_is
    jne .t2
    lea rdi, [g_gslots + SLOT]
    jmp .r
.t2:
    lea rdi, [k_output]
    call key_is
    jne .t3
    lea rdi, [g_gslots + 2 * SLOT]
    jmp .r
.t3:
    cmp r14, 6                  ; "blk.N.<name>"
    jb .none
    cmp dword [r13], 'blk.'
    jne .none
    mov ecx, 4
    xor edx, edx                ; layer number
.num:
    cmp rcx, r14
    jae .none
    movzx eax, byte [r13 + rcx]
    cmp al, '.'
    je .numd
    sub eax, '0'
    cmp eax, 9
    ja .none
    imul edx, edx, 10
    add edx, eax
    inc rcx
    cmp edx, 100000
    ja .none
    jmp .num
.numd:
    cmp edx, MAX_LAYERS
    jae .none
    push r13
    push r14
    lea r13, [r13 + rcx + 1]
    sub r14, rcx
    dec r14
    lea rdi, [slot_names]
    xor ecx, ecx                ; slot index
.sn:
    cmp byte [rdi], 0
    je .snno
    call key_is
    je .snyes
.snz:
    inc rdi
    cmp byte [rdi - 1], 0
    jne .snz
    inc ecx
    jmp .sn
.snyes:
    pop r14
    pop r13
    imul edx, edx, LAYER_BYTES
    shl ecx, 5                  ; * SLOT
    lea rdi, [g_layers]
    add rdi, rdx
    add rdi, rcx
    jmp .r
.snno:
    pop r14
    pop r13
.none:
    xor edi, edi
.r:
    pop rdx
    pop rcx
    pop rax
    ret

; the model makes sense? -> RAX = 0 or an error code
check_model:
    push rbx
    push r12
    ; defaults for missing values
    mov eax, [g_hp + HP_NHEAD]
    test eax, eax
    jz .missing
    mov ecx, [g_hp + HP_KLEN]
    test ecx, ecx
    jnz .kl
    mov eax, [g_hp + HP_NEMBD]
    xor edx, edx
    div dword [g_hp + HP_NHEAD]
    mov ecx, eax
    mov [g_hp + HP_KLEN], ecx
.kl:
    mov rax, E_HEADDIM
    cmp ecx, 128
    jne .r
    mov eax, [g_hp + HP_NHEADKV]
    test eax, eax
    jnz .kv
    mov eax, [g_hp + HP_NHEAD]
    mov [g_hp + HP_NHEADKV], eax
.kv:
    mov eax, [g_hp + HP_NHEAD]
    xor edx, edx
    div dword [g_hp + HP_NHEADKV]
    mov rax, E_SHAPE
    test edx, edx
    jnz .r
    vmovss xmm0, [g_hp + HP_EPS]
    vxorps xmm1, xmm1, xmm1
    vucomiss xmm0, xmm1
    jne .eps
    mov dword [g_hp + HP_EPS], 0x358637BD   ; 1e-6
.eps:
    vmovss xmm0, [g_hp + HP_ROPE]
    vucomiss xmm0, xmm1
    jne .rope
    mov dword [g_hp + HP_ROPE], 0x461C4000  ; 10000
.rope:
    mov rax, E_LAYERS
    mov ecx, [g_hp + HP_NLAYER]
    test ecx, ecx
    jz .r
    cmp ecx, MAX_LAYERS
    ja .r
    ; tokenizer and the global tensors
    mov rax, E_MISSING
    cmp qword [g_toks], 0
    je .r
    cmp qword [g_merges], 0
    je .r
    cmp dword [g_gslots + 16], 0        ; token_embd
    je .r
    cmp dword [g_gslots + SLOT + 16], 0 ; output_norm
    je .r
    cmp dword [g_gslots + 2 * SLOT + 16], 0     ; output: else the embedding
    jne .out
    lea rdi, [g_gslots + 2 * SLOT]
    lea rsi, [g_gslots]
    mov ecx, SLOT
    rep movsb
.out:
    mov eax, [g_gslots + 20]    ; vocabulary = embedding rows
    mov [g_nvocab], eax
    mov rax, E_TYPE             ; embedding: Q3_K, Q4_K, Q6_K, F32 or F16
    mov ecx, [g_gslots + 24]
    cmp ecx, GT_F32
    je .et
    cmp ecx, GT_F16
    je .et
    cmp ecx, GT_Q3_K
    je .et
    cmp ecx, GT_Q4_K
    je .et
    cmp ecx, GT_Q6_K
    jne .r
.et:
    lea rbx, [g_gslots + 2 * SLOT]      ; output matrix
    call check_matrix
    jnz .r
    lea rbx, [g_gslots + SLOT]
    call check_vector
    jnz .r
    ; every layer
    xor r12d, r12d
.layer:
    cmp r12d, [g_hp + HP_NLAYER]
    jae .ok
    imul ebx, r12d, LAYER_BYTES
    lea rax, [g_layers]
    add rbx, rax
    push rbx
    mov eax, S_ATTN_NORM
    call need_vector
    jnz .lr
    mov eax, S_FFN_NORM
    call need_vector
    jnz .lr
    mov eax, S_Q
    call need_matrix
    jnz .lr
    mov eax, S_K
    call need_matrix
    jnz .lr
    mov eax, S_V
    call need_matrix
    jnz .lr
    mov eax, S_O
    call need_matrix
    jnz .lr
    cmp dword [g_arch], 3       ; qwen3: per-head norms of Q and K
    je .nonorm
    mov eax, S_QNORM
    call need_vector
    jnz .lr
    mov eax, S_KNORM
    call need_vector
    jnz .lr
.nonorm:
    cmp dword [g_arch], 1
    jne .dense
    mov eax, S_ROUTER
    call need_matrix
    jnz .lr
    mov eax, S_GATE_E
    call need_matrix
    jnz .lr
    mov eax, S_UP_E
    call need_matrix
    jnz .lr
    mov eax, S_DOWN_E
    call need_matrix
    jnz .lr
    jmp .lok
.dense:
    mov eax, S_GATE
    call need_matrix
    jnz .lr
    mov eax, S_UP
    call need_matrix
    jnz .lr
    mov eax, S_DOWN
    call need_matrix
    jnz .lr
.lok:
    xor eax, eax
.lr:
    pop rbx
    jnz .r
    inc r12d
    jmp .layer
.ok:
    mov rax, E_SHAPE
    cmp dword [g_arch], 1
    jne .ok2
    mov ecx, [g_hp + HP_NEXPUSED]
    test ecx, ecx
    jz .r
    cmp ecx, MAX_EXPUSED
    ja .r
    cmp dword [g_hp + HP_NEXP], 256
    ja .r
    cmp dword [g_hp + HP_NFFEXP], 0
    je .r
.ok2:
    xor eax, eax
.r:
    pop r12
    pop rbx
    ret
.missing:
    mov rax, E_MISSING
    jmp .r

; RBX = layer, EAX = slot: present and usable? ZF = 1 if so, else RAX = error
need_matrix:
    push rbx
    shl eax, 5
    add rbx, rax
    call check_matrix
    pop rbx
    ret
need_vector:
    push rbx
    shl eax, 5
    add rbx, rax
    call check_vector
    pop rbx
    ret
check_matrix:                   ; RBX = slot
    mov rax, E_MISSING
    cmp dword [rbx + 16], 0
    je .no
    mov rax, E_TYPE
    mov ecx, [rbx + 24]
    cmp ecx, GT_F32
    je .f32
    cmp ecx, GT_Q3_K
    je .k
    cmp ecx, GT_Q4_K
    je .k
    cmp ecx, GT_Q6_K
    jne .no
.k:
    mov rax, E_SHAPE
    test dword [rbx + 16], 255
    jnz .no
    jmp .yes
.f32:
    mov rax, E_SHAPE
    test dword [rbx + 16], 31
    jnz .no
.yes:
    xor eax, eax
    ret
.no:
    test rax, rax               ; ZF = 0
    ret
check_vector:
    mov rax, E_MISSING
    cmp dword [rbx + 16], 0
    je .no
    mov rax, E_TYPE
    cmp dword [rbx + 24], GT_F32
    jne .no
    xor eax, eax
    ret
.no:
    test rax, rax
    ret

; Lay out the working memory -> RAX = bytes needed
%macro REGION 1                 ; RAX = bytes: g_p_%1 = offset
    push rax
    mov rcx, [g_wtotal]
    mov [g_p_%1], rcx
    add rax, 63
    and rax, -64
    add [g_wtotal], rax
    pop rax
%endmacro

plan_memory:
    push rbx
    mov qword [g_wtotal], 0
    mov eax, [g_nvocab]
    cmp rax, [g_ntok]
    jbe .v
    mov rax, [g_ntok]
    mov [g_nvocab], eax
.v:
    mov eax, [g_hp + HP_NHEADKV]
    shl eax, 8                  ; * 128 dims * 2 bytes (half floats)
    mov [g_kvrow], eax
    mov rax, [g_ntok]           ; token text pointers
    shl rax, 3
    REGION tokptr
    mov rax, [g_ntok]           ; vocabulary hash: a power of two >= 2 x tokens
    add rax, rax
    call pow2
    mov [g_vmask], rax
    dec qword [g_vmask]
    shl rax, 2
    REGION vhash
    mov rax, [g_nmerges]        ; merge hash
    add rax, rax
    call pow2
    mov [g_mmask], rax
    dec qword [g_mmask]
    bsf rcx, rax
    mov [g_mbits], ecx
    shl rax, 4
    REGION mhash
    mov eax, [g_nctx]           ; KV cache: layers x (K, V) x positions x row
    mov ecx, [g_kvrow]
    imul rax, rcx
    mov [g_kvhalf], rax
    add rax, rax
    mov [g_kvlayer], rax
    mov ecx, [g_hp + HP_NLAYER]
    imul rax, rcx
    REGION kv
    mov eax, [g_nctx]           ; attention scores: heads x (positions + 8)
    add eax, 8
    shl eax, 2
    mov [g_sstride], eax
    imul eax, [g_hp + HP_NHEAD]
    REGION scores
    mov eax, [g_nctx]
    shl rax, 2
    REGION hist
    mov eax, [g_nvocab]
    lea rax, [rax * 4 + 32]
    REGION logits
    mov eax, [g_hp + HP_NEMBD]
    shl eax, 2
    REGION x
    REGION xn
    REGION tmp
    mov eax, [g_hp + HP_NHEAD]
    shl eax, 9                  ; * 128 * 4
    REGION q
    REGION att
    mov eax, [g_hp + HP_NHEADKV]
    shl eax, 9
    REGION k
    REGION v
    mov eax, [g_hp + HP_NEXP]
    lea rax, [rax * 4 + 64]
    REGION router
    ; expert (or dense) hidden size
    mov eax, [g_hp + HP_NFFEXP]
    mov ecx, [g_hp + HP_NEXPUSED]
    cmp dword [g_arch], 1
    je .moe
    mov eax, [g_hp + HP_NFF]
    mov ecx, 1
.moe:
    mov [g_nffuse], eax
    mov [g_nusel], ecx
    mov ebx, eax
    imul eax, ecx
    shl rax, 2
    REGION g
    REGION u
    mov eax, [g_hp + HP_NEMBD]
    imul eax, [g_nusel]
    shl rax, 2
    REGION y
    ; 8-bit activations: the largest vector quantised
    mov eax, [g_hp + HP_NEMBD]
    mov ecx, [g_hp + HP_NHEAD]
    shl ecx, 7
    cmp eax, ecx
    jae .m1
    mov eax, ecx
.m1:
    call act_bytes
    REGION acta
    REGION actb
    mov eax, ebx
    call act_bytes
    mov [g_hstride], rax
    mov ecx, [g_nusel]
    imul rax, rcx
    REGION acth
    mov eax, BPE_MAX * 4 + 64
    REGION syms
    mov rax, [g_wtotal]
    pop rbx
    ret

pow2:                           ; RAX -> the next power of two (at least 1024)
    mov ecx, 1024
.l:
    cmp rcx, rax
    jae .d
    add rcx, rcx
    jmp .l
.d:
    mov rax, rcx
    ret

act_bytes:                      ; EAX = elements -> RAX = bytes of a Q8_K vector
    mov ecx, eax
    shr ecx, 8
    shl ecx, 2                  ; scales
    mov edx, eax
    shr edx, 3                  ; sums of 16 (int16)
    add eax, ecx
    add eax, edx
    add eax, 63
    and eax, -64
    ret

; =============================================================================
;  Setup: pointers into the working memory, the tokenizer, RoPE
; =============================================================================
EXPORT llm_setup
llm_setup:
    PROLOG
    mov [g_work], rcx
    test edx, edx
    jnz .t
    mov edx, 1
.t:
    mov [g_nthreads], edx
    lea rsi, [g_p_first]
    lea rdi, [g_p_last]
.p:
    cmp rsi, rdi
    jae .pd
    add [rsi], rcx
    add rsi, 8
    jmp .p
.pd:
    ; token texts
    mov rsi, [g_toks]
    mov rdi, [g_p_tokptr]
    mov rcx, [g_ntok]
.tp:
    test rcx, rcx
    jz .tpd
    mov [rdi], rsi
    add rdi, 8
    mov rax, [rsi]
    lea rsi, [rsi + rax + 8]
    dec rcx
    jmp .tp
.tpd:
    ; vocabulary hash
    mov rdi, [g_p_vhash]
    mov rcx, [g_vmask]
    inc rcx
    xor eax, eax
    rep stosd
    xor ebx, ebx
.vh:
    cmp rbx, [g_ntok]
    jae .vhd
    mov rax, [g_p_tokptr]
    mov rsi, [rax + rbx * 8]
    mov rdx, [rsi]
    add rsi, 8
    call fnv                    ; RSI, RDX -> EAX
    mov rdi, [g_p_vhash]
.vp:
    and rax, [g_vmask]
    cmp dword [rdi + rax * 4], 0
    je .vput
    inc rax
    jmp .vp
.vput:
    lea ecx, [ebx + 1]
    mov [rdi + rax * 4], ecx
    inc rbx
    jmp .vh
.vhd:
    ; bytes -> characters (GPT-2 byte-level scheme) and back
    lea rdi, [cp2byte]
    mov ecx, 324
    mov ax, 0xFFFF
    rep stosw
    xor ebx, ebx
.bt:
    mov eax, ebx
    call byte_cp                ; EAX byte -> EAX code point
    lea rdx, [cp2byte]
    mov [rdx + rax * 2], bx
    lea rsi, [g_utf]            ; UTF-8 of it -> token id
    call utf8_put               ; EAX -> bytes at RSI, ECX = length
    mov edx, ecx
    lea rsi, [g_utf]
    call vocab_find
    lea rdx, [byte_tok]
    mov [rdx + rbx * 4], eax
    inc ebx
    cmp ebx, 256
    jb .bt
    ; merges: (left, right) -> rank, result
    mov rdi, [g_p_mhash]
    mov rcx, [g_mmask]
    inc rcx
    shl rcx, 1
    xor eax, eax
    rep stosq
    mov rsi, [g_merges]
    xor r12d, r12d              ; rank
.mg:
    cmp r12, [g_nmerges]
    jae .mgd
    mov r13, [rsi]              ; length
    lea r14, [rsi + 8]          ; text
    lea rsi, [r14 + r13]
    push rsi
    xor ecx, ecx                ; find the space
.sp:
    cmp rcx, r13
    jae .mgskip
    cmp byte [r14 + rcx], ' '
    je .spf
    inc rcx
    jmp .sp
.spf:
    mov r15, rcx                ; left length
    mov rsi, r14
    mov rdx, r15
    call vocab_find
    test eax, eax
    js .mgskip
    mov ebx, eax                ; left id
    lea rsi, [r14 + r15 + 1]
    mov rdx, r13
    sub rdx, r15
    dec rdx
    call vocab_find
    test eax, eax
    js .mgskip
    mov ebp, eax                ; right id
    mov rsi, r14                ; left + right
    mov rdx, r15
    lea r8, [r14 + r15 + 1]
    mov r9, r13
    sub r9, r15
    dec r9
    call vocab_find2
    test eax, eax
    js .mgskip
    mov r8d, eax                ; result id
    mov rax, rbx
    shl rax, 32
    or rax, rbp                 ; key
    mov rdx, rax
    mov rcx, 0x9E3779B97F4A7C15
    imul rdx, rcx
    mov ecx, 64
    sub ecx, [g_mbits]
    shr rdx, cl
    mov rdi, [g_p_mhash]
.mp:
    shl rdx, 4
    cmp qword [rdi + rdx + 8], 0
    je .mput
    cmp [rdi + rdx], rax
    je .mgskip                  ; the first rank wins
    shr rdx, 4
    inc rdx
    and rdx, [g_mmask]
    jmp .mp
.mput:
    mov [rdi + rdx], rax
    lea rax, [r12 + 1]
    shl rax, 32
    or rax, r8
    mov [rdi + rdx + 8], rax
.mgskip:
    pop rsi
    inc r12
    jmp .mg
.mgd:
    ; special tokens (control / user-defined, written like <...>)
    mov dword [g_nspecial], 0
    cmp qword [g_ttype], 0
    je .spd
    xor ebx, ebx
.spl:
    cmp rbx, [g_ntok]
    jae .spd
    mov rax, [g_ttype]
    mov eax, [rax + rbx * 4]
    cmp eax, 3
    je .spc
    cmp eax, 4
    jne .spn
.spc:
    mov rax, [g_p_tokptr]
    mov rsi, [rax + rbx * 8]
    cmp qword [rsi], 2
    jb .spn
    cmp byte [rsi + 8], '<'
    jne .spn
    mov eax, [g_nspecial]
    cmp eax, MAX_SPECIAL
    jae .spd
    lea rdx, [g_special]
    mov [rdx + rax * 4], ebx
    inc dword [g_nspecial]
.spn:
    inc rbx
    jmp .spl
.spd:
    ; end-of-turn tokens
    mov eax, [g_eos]
    mov [g_eog], eax
    lea rsi, [k_imend]
    mov edx, 10
    call vocab_find
    mov [g_eog + 4], eax
    lea rsi, [k_eot]
    mov edx, 13
    call vocab_find
    mov [g_eog + 8], eax
    ; RoPE frequencies: base ^ (-2i / 128), with the x87 unit
    finit
    fld1
    fld dword [g_hp + HP_ROPE]
    fyl2x                       ; log2(base)
    fstp qword [g_tmpd]
    xor ebx, ebx
.rf:
    mov [g_tmpi], ebx
    fild dword [g_tmpi]
    fmul qword [g_tmpd]
    fmul qword [c_m1_64]        ; * (-1/64) = -2i/128 * log2(base)
    call x87_exp2
    lea rax, [g_freq]
    fstp dword [rax + rbx * 4]
    inc ebx
    cmp ebx, 64
    jb .rf
    mov dword [g_attscale], 0x3DB504F3      ; 1 / sqrt(128)
    mov rax, 0x853C49E6748FEA9B
    mov [g_rng], rax
    xor eax, eax
    EPILOG
    ret

; ST0 = x -> ST0 = 2^x
x87_exp2:
    fld st0
    frndint
    fsub st1, st0
    fxch st1
    f2xm1
    fld1
    faddp st1, st0
    fscale
    fstp st1
    ret

; RSI, RDX = bytes -> EAX = FNV-1a hash
fnv:
    push rsi
    push rdx
    mov eax, 2166136261
.l:
    test rdx, rdx
    jz .d
    movzx ecx, byte [rsi]
    xor eax, ecx
    imul eax, eax, 16777619
    inc rsi
    dec rdx
    jmp .l
.d:
    pop rdx
    pop rsi
    ret

; RSI, RDX = text -> EAX = token id or -1
vocab_find:
    push rbx
    push rdi
    push r8
    push r9
    mov r8, rsi
    mov r9, rdx
    call fnv
    mov rbx, [g_p_vhash]
.p:
    and rax, [g_vmask]
    mov ecx, [rbx + rax * 4]
    test ecx, ecx
    jz .no
    dec ecx
    mov rdi, [g_p_tokptr]
    mov rdi, [rdi + rcx * 8]
    cmp [rdi], r9
    jne .n
    push rcx
    push rsi
    mov rsi, r8
    add rdi, 8
    mov rcx, r9
    test rcx, rcx
    jz .eq
    repe cmpsb
.eq:
    pop rsi
    pop rcx
    je .yes
.n:
    inc rax
    jmp .p
.yes:
    mov eax, ecx
    jmp .r
.no:
    mov eax, -1
.r:
    pop r9
    pop r8
    pop rdi
    pop rbx
    ret

; RSI, RDX = first part, R8, R9 = second part -> EAX = id of the joined
; text, or -1
vocab_find2:
    push rbx
    push rdi
    push r10
    push r11
    mov eax, 2166136261         ; FNV-1a over both parts
    mov r10, rsi
    mov r11, rdx
.h1:
    test r11, r11
    jz .h1d
    movzx ecx, byte [r10]
    xor eax, ecx
    imul eax, eax, 16777619
    inc r10
    dec r11
    jmp .h1
.h1d:
    mov r10, r8
    mov r11, r9
.h2:
    test r11, r11
    jz .h2d
    movzx ecx, byte [r10]
    xor eax, ecx
    imul eax, eax, 16777619
    inc r10
    dec r11
    jmp .h2
.h2d:
    lea r10, [rdx + r9]         ; joined length
    mov rbx, [g_p_vhash]
.p:
    and rax, [g_vmask]
    mov ecx, [rbx + rax * 4]
    test ecx, ecx
    jz .no
    dec ecx
    mov rdi, [g_p_tokptr]
    mov rdi, [rdi + rcx * 8]
    cmp [rdi], r10
    jne .n
    push rcx
    push rsi
    add rdi, 8
    mov rcx, rdx
    test rcx, rcx
    jz .e1
    repe cmpsb
    jne .ne
.e1:
    mov rsi, r8
    mov rcx, r9
    test rcx, rcx
    jz .ne
    repe cmpsb
.ne:
    pop rsi
    pop rcx
    je .yes
.n:
    inc rax
    jmp .p
.yes:
    mov eax, ecx
    jmp .r
.no:
    mov eax, -1
.r:
    pop r11
    pop r10
    pop rdi
    pop rbx
    ret

; EAX = byte -> EAX = its character in the byte-level vocabulary
byte_cp:
    cmp eax, 33
    jb .np
    cmp eax, 126
    jbe .same
    cmp eax, 161
    jb .np
    cmp eax, 173
    je .np
.same:
    ret
.np:                            ; 256 + its place among the other bytes
    push rcx
    push rdx
    mov edx, eax
    xor ecx, ecx
    xor eax, eax
.c:
    cmp eax, edx
    jae .d
    cmp eax, 33
    jb .y
    cmp eax, 126
    jbe .nx
    cmp eax, 161
    jb .y
    cmp eax, 173
    jne .nx
.y:
    inc ecx
.nx:
    inc eax
    jmp .c
.d:
    lea eax, [ecx + 256]
    pop rdx
    pop rcx
    ret

; EAX = code point (< 0x800) -> UTF-8 at RSI, ECX = length
utf8_put:
    cmp eax, 0x80
    jae .two
    mov [rsi], al
    mov ecx, 1
    ret
.two:
    mov ecx, eax
    shr ecx, 6
    or cl, 0xC0
    mov [rsi], cl
    mov ecx, eax
    and cl, 0x3F
    or cl, 0x80
    mov [rsi + 1], cl
    mov ecx, 2
    ret

; EAX = left id, EDX = right id -> EAX = rank (0xFFFFFFFF = none), EDX = result
merge_find:
    push rbx
    push rcx
    push rdi
    shl rax, 32
    or rax, rdx
    mov rdx, rax
    mov rcx, 0x9E3779B97F4A7C15
    imul rdx, rcx
    mov ecx, 64
    sub ecx, [g_mbits]
    shr rdx, cl
    mov rdi, [g_p_mhash]
.p:
    mov rbx, rdx
    shl rbx, 4
    mov rcx, [rdi + rbx + 8]
    test rcx, rcx
    jz .no
    cmp [rdi + rbx], rax
    je .yes
    inc rdx
    and rdx, [g_mmask]
    jmp .p
.yes:
    mov edx, ecx
    shr rcx, 32
    mov eax, ecx
    jmp .r
.no:
    mov eax, -1
.r:
    pop rdi
    pop rcx
    pop rbx
    ret

; =============================================================================
;  Tokenizer: Qwen2's pre-tokenizer rules, then byte-level BPE
; =============================================================================
EXPORT llm_tokenize
llm_tokenize:                   ; RCX text, RDX length, R8 out, R9D max
    PROLOG
    mov [tk_out], r8
    mov dword [tk_n], 0
    mov [tk_max], r9d
    mov rsi, rcx
    lea rdi, [rcx + rdx]
.l:
    cmp rsi, rdi
    jae .d
    call special_at             ; RSI, RDI -> EAX id, RDX length (0 = none)
    test rdx, rdx
    jz .seg
    call tk_emit
    add rsi, rdx
    jmp .l
.seg:                           ; text up to the next special token
    lea rbx, [rsi + 1]
.s:
    cmp rbx, rdi
    jae .sd
    cmp byte [rbx], '<'
    jne .sn
    push rsi
    mov rsi, rbx
    call special_at
    pop rsi
    test rdx, rdx
    jnz .sd
.sn:
    inc rbx
    jmp .s
.sd:
    push rdi
    mov rdi, rbx
.pt:
    cmp rsi, rdi
    jae .ptd
    call pretok                 ; RSI, RDI -> RAX end of the piece
    mov r12, rax
    call bpe_piece              ; RSI .. R12
    mov rsi, r12
    jmp .pt
.ptd:
    pop rdi
    jmp .l
.d:
    mov eax, [tk_n]
    EPILOG
    ret

tk_emit:                        ; EAX = token
    push rcx
    push rdx
    mov ecx, [tk_n]
    cmp ecx, [tk_max]
    jae .r
    mov rdx, [tk_out]
    mov [rdx + rcx * 4], eax
    inc dword [tk_n]
.r:
    pop rdx
    pop rcx
    ret

; RSI = text, RDI = end -> EAX = id, RDX = length of a special token at RSI
special_at:
    xor edx, edx
    cmp byte [rsi], '<'
    jne .r
    push rbx
    push rcx
    push r8
    push r9
    push r10
    xor r8d, r8d                ; best length
    xor r9d, r9d                ; best id
    xor ebx, ebx
.l:
    cmp ebx, [g_nspecial]
    jae .d
    lea rax, [g_special]
    mov r10d, [rax + rbx * 4]
    mov rax, [g_p_tokptr]
    mov rax, [rax + r10 * 8]
    mov rcx, [rax]
    cmp rcx, r8
    jbe .n
    mov rdx, rdi
    sub rdx, rsi
    cmp rcx, rdx
    ja .n
    push rsi
    push rdi
    lea rdi, [rax + 8]
    mov rdx, rcx
    repe cmpsb
    pop rdi
    pop rsi
    jne .n
    mov r8, rdx
    mov r9d, r10d
.n:
    inc ebx
    jmp .l
.d:
    mov rdx, r8
    mov eax, r9d
    pop r10
    pop r9
    pop r8
    pop rcx
    pop rbx
.r:
    ret

; character classes
C_LETTER    equ 1
C_DIGIT     equ 2
C_SPACE     equ 3
C_NL        equ 4
C_OTHER     equ 5

%macro CLS 3                    ; reg32, same reg64, address -> class of the byte
    movzx %1, byte [%3]
    push rdx
    lea rdx, [cls_tab]
    movzx %1, byte [rdx + %2]
    pop rdx
%endmacro

; RSI = position, RDI = end -> RAX = end of the next pre-token. The rules
; (Qwen2's regex, with every byte >= 0x80 counted as a letter):
;   's 't 're 've 'm 'll 'd | [^\r\n\p{L}\p{N}]?\p{L}+ | \p{N} |
;   ' '?[^\s\p{L}\p{N}]+[\r\n]* | \s*[\r\n]+ | \s+(?!\S) | \s+
pretok:
    push rbx
    push rcx
    push rdx
    mov rax, rsi
    movzx ebx, byte [rsi]
    lea rdx, [rsi + 1]          ; next position
    ; contractions
    cmp bl, "'"
    jne .letters
    cmp rdx, rdi
    jae .letters
    movzx ecx, byte [rdx]
    or cl, 0x20
    cmp cl, 's'
    je .two
    cmp cl, 't'
    je .two
    cmp cl, 'm'
    je .two
    cmp cl, 'd'
    je .two
    lea rax, [rsi + 2]
    cmp rax, rdi
    jae .letters0
    movzx eax, byte [rsi + 2]
    or al, 0x20
    cmp cl, 'r'
    jne .c2
    cmp al, 'e'
    je .three
.c2:
    cmp cl, 'v'
    jne .c3
    cmp al, 'e'
    je .three
.c3:
    cmp cl, 'l'
    jne .letters0
    cmp al, 'l'
    je .three
.letters0:
    mov rax, rsi
.letters:
    CLS ecx, rcx, rsi
    cmp ecx, C_LETTER
    je .lrun
    cmp ecx, C_DIGIT
    je .one
    cmp ecx, C_NL
    je .ws
    cmp rdx, rdi                ; one other character, then letters?
    jae .notl
    CLS eax, rax, rdx
    cmp eax, C_LETTER
    jne .notl
    inc rdx
    jmp .lrun2
.lrun:
.lrun2:
    cmp rdx, rdi
    jae .end
    CLS eax, rax, rdx
    cmp eax, C_LETTER
    jne .end
    inc rdx
    jmp .lrun2
.notl:
    ; punctuation run, optionally after one space
    cmp ecx, C_OTHER
    je .prun
    cmp bl, ' '
    jne .ws
    cmp rdx, rdi
    jae .ws
    CLS eax, rax, rdx
    cmp eax, C_OTHER
    jne .ws
.prun:
    cmp rdx, rdi
    jae .end
    CLS eax, rax, rdx
    cmp eax, C_OTHER
    jne .pnl
    inc rdx
    jmp .prun
.pnl:
    cmp rdx, rdi
    jae .end
    CLS eax, rax, rdx
    cmp eax, C_NL
    jne .end
    inc rdx
    jmp .pnl
.ws:                            ; whitespace run
    mov rdx, rsi
    xor ebx, ebx                ; end after the last newline
.wl:
    cmp rdx, rdi
    jae .wd
    CLS eax, rax, rdx
    cmp eax, C_NL
    je .wnl
    cmp eax, C_SPACE
    jne .wd
    inc rdx
    jmp .wl
.wnl:
    inc rdx
    mov rbx, rdx
    jmp .wl
.wd:
    test rbx, rbx
    jz .wnonl
    mov rdx, rbx
    jmp .end
.wnonl:
    cmp rdx, rdi                ; at the end: all of it
    jae .end
    mov rax, rdx                ; else leave the last space for the next word
    sub rax, rsi
    cmp rax, 2
    jb .end
    dec rdx
    jmp .end
.one:
    lea rdx, [rsi + 1]
    jmp .end
.two:
    lea rdx, [rsi + 2]
    jmp .end
.three:
    lea rdx, [rsi + 3]
.end:
    mov rax, rdx
    cmp rax, rsi                ; always move on
    ja .r
    lea rax, [rsi + 1]
.r:
    pop rdx
    pop rcx
    pop rbx
    ret

; RSI .. R12 = one pre-token: byte-level BPE, tokens appended
bpe_piece:
    push rsi
.chunk:
    mov rcx, r12
    sub rcx, rsi
    jbe .done
    cmp rcx, BPE_MAX
    jbe .c
    mov ecx, BPE_MAX
.c:
    mov rbx, [g_p_syms]         ; symbols = the bytes' tokens
    xor edx, edx
.b:
    movzx eax, byte [rsi + rdx]
    lea r8, [byte_tok]
    mov eax, [r8 + rax * 4]
    mov [rbx + rdx * 4], eax
    inc edx
    cmp edx, ecx
    jb .b
    add rsi, rcx
    mov r13d, ecx               ; symbol count
.merge:
    cmp r13d, 2
    jb .out
    mov r14d, -1                ; best rank
    xor r15d, r15d              ; best position
    xor ebp, ebp                ; result
    xor r9d, r9d
.scan:
    lea eax, [r9d + 1]
    cmp eax, r13d
    jae .scand
    mov eax, [rbx + r9 * 4]
    mov edx, [rbx + r9 * 4 + 4]
    test eax, eax
    js .sn
    test edx, edx
    js .sn
    call merge_find
    cmp eax, r14d
    jae .sn
    mov r14d, eax
    mov r15d, r9d
    mov ebp, edx
.sn:
    inc r9d
    jmp .scan
.scand:
    cmp r14d, -1
    je .out
    mov [rbx + r15 * 4], ebp    ; merge the pair, close the gap
    lea r9d, [r15d + 1]
.mv:
    lea eax, [r9d + 1]
    cmp eax, r13d
    jae .mvd
    mov eax, [rbx + r9 * 4 + 4]
    mov [rbx + r9 * 4], eax
    inc r9d
    jmp .mv
.mvd:
    dec r13d
    jmp .merge
.out:
    xor r9d, r9d
.o:
    cmp r9d, r13d
    jae .chunk
    mov eax, [rbx + r9 * 4]
    test eax, eax
    js .on
    call tk_emit
.on:
    inc r9d
    jmp .o
.done:
    pop rsi
    ret

EXPORT llm_token_id
llm_token_id:                   ; RCX text, RDX length -> RAX id or -1
    PROLOG
    mov rsi, rcx
    call vocab_find
    movsxd rax, eax
    EPILOG
    ret

EXPORT llm_token_str
llm_token_str:                  ; ECX id, RDX out -> RAX length
    PROLOG
    xor eax, eax
    cmp ecx, [g_nvocab]
    jae .r
    mov rdi, rdx
    mov rax, [g_p_tokptr]
    mov rsi, [rax + rcx * 8]
    mov r8, [rsi]               ; length
    add rsi, 8
    mov r9d, 1                  ; type (normal if unknown)
    mov rax, [g_ttype]
    test rax, rax
    jz .ty
    mov r9d, [rax + rcx * 4]
.ty:
    xor eax, eax
    cmp r9d, 3                  ; control tokens print nothing
    je .r
    cmp r9d, 4                  ; user-defined ones are stored as they are
    jne .dec
    mov rcx, r8
    rep movsb
    mov rax, r8
    jmp .r
.dec:
    lea r10, [rsi + r8]
    mov rdx, rdi
.c:
    cmp rsi, r10
    jae .cd
    movzx eax, byte [rsi]
    inc rsi
    cmp eax, 0x80
    jb .cp
    mov ecx, eax
    and ecx, 0xE0
    cmp ecx, 0xC0
    jne .bad
    cmp rsi, r10
    jae .bad
    and eax, 0x1F
    shl eax, 6
    movzx ecx, byte [rsi]
    inc rsi
    and ecx, 0x3F
    or eax, ecx
.cp:
    cmp eax, 324
    jae .q
    lea rcx, [cp2byte]
    movzx eax, word [rcx + rax * 2]
    cmp eax, 0xFFFF
    je .q
    mov [rdi], al
    inc rdi
    jmp .c
.bad:                           ; skip the rest of a long sequence
    cmp rsi, r10
    jae .q
    movzx ecx, byte [rsi]
    and ecx, 0xC0
    cmp ecx, 0x80
    jne .q
    inc rsi
    jmp .bad
.q:
    mov byte [rdi], '?'
    inc rdi
    jmp .c
.cd:
    mov rax, rdi
    sub rax, rdx
.r:
    EPILOG
    ret

EXPORT llm_is_eog
llm_is_eog:                     ; ECX id -> RAX 1 / 0
    xor eax, eax
    cmp ecx, [g_eog]
    je .y
    cmp ecx, [g_eog + 4]
    je .y
    cmp ecx, [g_eog + 8]
    jne .r
.y:
    mov eax, 1
.r:
    ret

EXPORT llm_get
llm_get:                        ; ECX = LG_* -> RAX
    xor eax, eax
    cmp ecx, LG_WTYPE
    ja .r
    lea rax, [lg_table]
    movzx ecx, word [rax + rcx * 2]
    lea rax, [g_hp]
    mov eax, [rax + rcx]
.r:
    ret

EXPORT llm_errstr
llm_errstr:                     ; ECX = error code -> RAX = message
    neg ecx
    cmp ecx, 9
    jbe .ok
    xor ecx, ecx
.ok:
    lea rax, [err_msgs]
.l:
    test ecx, ecx
    jz .d
.z:
    inc rax
    cmp byte [rax - 1], 0
    jne .z
    dec ecx
    jmp .l
.d:
    ret

EXPORT llm_seed
llm_seed:
    test rcx, rcx
    jnz .s
    inc rcx
.s:
    mov [g_rng], rcx
    ret

EXPORT llm_set_mwait
llm_set_mwait:
    mov [g_mwait], cl
    ret

EXPORT llm_debug
llm_debug:                      ; RCX = buffer for each layer's output, or 0
    mov [g_dbg], rcx
    ret

; =============================================================================
;  Worker threads
; =============================================================================
EXPORT llm_worker
llm_worker:
    PROLOG
.reg:                           ; sign in, unless sign-in is closed
    mov eax, [g_reg]
    test eax, 0x80000000
    jnz .out
    lea edx, [eax + 1]
    lock cmpxchg [g_reg], edx
    jne .reg
    xor r12d, r12d              ; last job seen
.wait:
    mov eax, [job_gen]
    cmp eax, r12d
    jne .go
    cmp byte [g_mwait], 0
    je .spin
    lea rax, [job_gen]          ; sleep until job_gen is written
    xor ecx, ecx
    xor edx, edx
    monitor
    mov eax, [job_gen]
    cmp eax, r12d
    jne .go
    xor eax, eax
    xor ecx, ecx
    mwait
    jmp .wait
.spin:
    pause
    jmp .wait
.go:
    mov r12d, eax
    cmp byte [g_quit], 0
    jne .quit
.claim:
    mov eax, 1
    lock xadd [job_next], eax
    cmp eax, [job_n]
    jae .left
    mov ecx, eax
    call [job_func]
    lock inc dword [job_done]
    jmp .claim
.left:
    lock inc dword [job_exited]
    jmp .wait
.quit:
    lock inc dword [job_exited]
.out:
    EPILOG
    ret

EXPORT llm_close_workers
llm_close_workers:              ; -> RAX = workers signed in
    PROLOG
    mov eax, [g_nthreads]
    dec eax
    mov ebx, eax
    mov r12, 400000000          ; patience: a few hundred million spins
.w:
    mov eax, [g_reg]
    cmp eax, ebx
    jae .d
    pause
    dec r12
    jnz .w
.d:
    lock bts dword [g_reg], 31
    mov eax, [g_reg]
    and eax, 0x7FFFFFFF
    mov [g_nworkers], eax
    EPILOG
    ret

EXPORT llm_stop
llm_stop:
    PROLOG
    mov byte [g_quit], 1
    mov dword [job_exited], 0
    lock inc dword [job_gen]
    mov r12, 400000000
.w:
    mov eax, [job_exited]
    cmp eax, [g_nworkers]
    jae .d
    pause
    dec r12
    jnz .w
.d:
    EPILOG
    ret

; RCX = function (called with ECX = item), EDX = items: run them on every
; thread, return when all are done
run_job:
    push rbx
    mov [job_func], rcx
    mov [job_n], edx
    mov dword [job_next], 0
    mov dword [job_done], 0
    mov dword [job_exited], 0
    lock inc dword [job_gen]
.claim:
    mov eax, 1
    lock xadd [job_next], eax
    cmp eax, [job_n]
    jae .wait
    mov ecx, eax
    call [job_func]
    lock inc dword [job_done]
    jmp .claim
.wait:
    mov eax, [job_n]
.w1:
    cmp [job_done], eax
    jae .w2
    pause
    jmp .w1
.w2:
    mov eax, [g_nworkers]
.w3:
    cmp [job_exited], eax
    jae .d
    pause
    jmp .w3
.d:
    pop rbx
    ret

; =============================================================================
;  Matrix x vector
; =============================================================================
mv_reset:
    mov dword [mv_n], 0
    ret

; RCX = slot, EDX = expert, R8 = 8-bit activations, R9 = output; for F32
; matrices the float activations are taken from mv_f32
mv_add:
    push rbx
    push rdi
    mov eax, [mv_n]
    shl eax, 6
    lea rdi, [mv_tasks]
    add rdi, rax
    inc dword [mv_n]
    mov rax, [rcx + 8]          ; row bytes
    mov [rdi + T_RB], rax
    mov ebx, [rcx + 20]         ; rows
    mov [rdi + T_ROWS], ebx
    imul rax, rbx
    mov edx, edx
    imul rax, rdx               ; expert offset
    add rax, [rcx]
    mov [rdi + T_W], rax
    mov eax, [rcx + 16]
    mov [rdi + T_COLS], eax
    mov [rdi + T_Y], r9
    mov eax, [rcx + 24]
    cmp eax, GT_F32
    je .f32
    mov [rdi + T_ACT], r8
    cmp eax, GT_Q6_K
    je .q6
    cmp eax, GT_Q3_K
    je .q3
    lea rax, [k_q4k]
    jmp .k
.q3:
    lea rax, [k_q3k]
    jmp .k
.q6:
    lea rax, [k_q6k]
    jmp .k
.f32:
    mov rax, [mv_f32]
    mov [rdi + T_ACT], rax
    lea rax, [k_f32]
.k:
    mov [rdi + T_KERN], rax
    pop rdi
    pop rbx
    ret

mv_run:
    lea r8, [mv_tasks]
    mov ecx, [mv_n]
    xor edx, edx                ; items so far
.p:
    test ecx, ecx
    jz .go
    mov [r8 + T_START], edx
    mov eax, [r8 + T_ROWS]
    add eax, CHUNK - 1
    shr eax, 4
    add edx, eax
    mov [r8 + T_END], edx
    add r8, TASK
    dec ecx
    jmp .p
.go:
    lea rcx, [job_mv]
    jmp run_job

job_mv:                         ; ECX = item
    PROLOG
    lea r15, [mv_tasks]
.f:
    cmp ecx, [r15 + T_END]
    jb .found
    add r15, TASK
    jmp .f
.found:
    sub ecx, [r15 + T_START]
    shl ecx, 4
    mov r12d, ecx               ; first row
    lea r13d, [ecx + CHUNK]
    cmp r13d, [r15 + T_ROWS]
    jbe .e
    mov r13d, [r15 + T_ROWS]
.e:
    mov rbp, [r15 + T_RB]
    mov r14, [r15 + T_Y]
.row:
    cmp r12d, r13d
    jae .d
    mov rsi, rbp
    imul rsi, r12
    add rsi, [r15 + T_W]
    mov rdi, [r15 + T_ACT]
    mov ecx, [r15 + T_COLS]
    call [r15 + T_KERN]
    vmovss [r14 + r12 * 4], xmm0
    inc r12d
    jmp .row
.d:
    EPILOG
    ret

; ---- row kernels: RSI = row, RDI = activations, ECX = columns -> XMM0.
; They may change RAX, RBX, RCX, RDX, RSI, RDI, R8-R11 and every YMM register.

; Q4_K: blocks of 256 = two half-float scales (d, dmin), 12 bytes of 6-bit
; sub-block scales and minimums, 128 bytes of 4-bit values.
k_q4k:
    mov r8d, ecx
    shr r8d, 8                  ; blocks
    lea r9, [rdi + rcx]         ; activation scales
    lea r10, [r9 + r8 * 4]      ; activation sums of 16
    vmovdqu ymm15, [c_0f]
    vxorps ymm7, ymm7, ymm7
    vxorps xmm8, xmm8, xmm8
.b:
    vmovd xmm0, [rsi]
    vcvtph2ps xmm0, xmm0        ; d, dmin
    vbroadcastss xmm1, [r9]
    vmulps xmm0, xmm0, xmm1
    vbroadcastss ymm9, xmm0
    vmovshdup xmm10, xmm0
    vbroadcastss xmm10, xmm10
    ; 6-bit scales and minimums (as llama.cpp unpacks them)
    mov eax, [rsi + 4]
    mov edx, [rsi + 8]
    mov r11d, [rsi + 12]
    mov ecx, r11d
    shr ecx, 4
    and ecx, 0x0F0F0F0F
    mov ebx, edx
    shr ebx, 6
    and ebx, 0x03030303
    shl ebx, 4
    or ecx, ebx                 ; minimums 4-7
    mov ebx, edx
    and ebx, 0x3F3F3F3F         ; minimums 0-3
    and r11d, 0x0F0F0F0F
    mov edx, eax
    shr edx, 6
    and edx, 0x03030303
    shl edx, 4
    or edx, r11d                ; scales 4-7
    and eax, 0x3F3F3F3F         ; scales 0-3
    vmovd xmm2, eax
    vpinsrd xmm2, xmm2, edx, 1
    vpmovzxbw xmm2, xmm2
    vinserti128 ymm2, ymm2, xmm2, 1
    vmovd xmm3, ebx
    vpinsrd xmm3, xmm3, ecx, 1
    vpmovzxbw xmm3, xmm3
    vmovdqu ymm4, [r10]         ; minimum terms: m[j] * (sum of 32 activations)
    vextracti128 xmm5, ymm4, 1
    vphaddw xmm4, xmm4, xmm5
    vpmaddwd xmm3, xmm3, xmm4
    vcvtdq2ps xmm3, xmm3
    vfmadd231ps xmm8, xmm3, xmm10
    vpxor xmm11, xmm11, xmm11
%assign j 0
%rep 4
    vmovdqu ymm0, [rsi + 16 + 32 * j]
    vpand ymm1, ymm0, ymm15
    vpsrlw ymm0, ymm0, 4
    vpand ymm0, ymm0, ymm15
    vpmaddubsw ymm1, ymm1, [rdi + 64 * j]
    vpmaddubsw ymm0, ymm0, [rdi + 64 * j + 32]
    vpshufb ymm5, ymm2, [c_shuf4 + 64 * j]
    vpshufb ymm6, ymm2, [c_shuf4 + 64 * j + 32]
    vpmaddwd ymm1, ymm1, ymm5
    vpmaddwd ymm0, ymm0, ymm6
    vpaddd ymm11, ymm11, ymm1
    vpaddd ymm11, ymm11, ymm0
%assign j j + 1
%endrep
    vcvtdq2ps ymm11, ymm11
    vfmadd231ps ymm7, ymm11, ymm9
    add rsi, 144
    add rdi, 256
    add r9, 4
    add r10, 32
    dec r8d
    jnz .b
    HSUM 7
    vmovss xmm2, xmm0, xmm0
    vmovhlps xmm1, xmm8, xmm8
    vaddps xmm0, xmm8, xmm1
    vmovshdup xmm1, xmm0
    vaddss xmm0, xmm0, xmm1
    vsubss xmm0, xmm2, xmm0
    ret

; Q6_K: blocks of 256 = 128 bytes of low 4 bits, 64 bytes of high 2 bits,
; 16 signed scales, one half-float scale. Values are 0..63, minus 32.
k_q6k:
    mov r8d, ecx
    shr r8d, 8
    lea r9, [rdi + rcx]
    lea r10, [r9 + r8 * 4]
    vmovdqu ymm15, [c_0f]
    vmovdqu ymm14, [c_30]
    vxorps ymm7, ymm7, ymm7
.b:
    movzx eax, word [rsi + 208]
    vmovd xmm0, eax
    vcvtph2ps xmm0, xmm0
    vmulss xmm0, xmm0, [r9]
    vbroadcastss ymm9, xmm0
    vpmovsxbw ymm8, oword [rsi + 192]         ; the 16 scales
    vpmaddwd ymm6, ymm8, [r10]          ; minus 32 x sum of each 16, scaled
    vpslld ymm6, ymm6, 5
    vpxor xmm11, xmm11, xmm11
%assign n 0
%rep 2
%if n = 0
    vpermq ymm10, ymm8, 0x44
%else
    vpermq ymm10, ymm8, 0xEE
%endif
    vmovdqu ymm12, [rsi + 64 * n]
    vmovdqu ymm13, [rsi + 64 * n + 32]
    vmovdqu ymm5, [rsi + 128 + 32 * n]
    ; values 0-31: low nibbles of A, bits 0-1 of H
    vpand ymm0, ymm12, ymm15
    vpsllw ymm1, ymm5, 4
    vpand ymm1, ymm1, ymm14
    vpor ymm0, ymm0, ymm1
    vpmaddubsw ymm0, ymm0, [rdi + 128 * n]
    vpshufb ymm1, ymm10, [c_shuf6]
    vpmaddwd ymm0, ymm0, ymm1
    vpaddd ymm11, ymm11, ymm0
    ; 32-63: low nibbles of B, bits 2-3
    vpand ymm0, ymm13, ymm15
    vpsllw ymm1, ymm5, 2
    vpand ymm1, ymm1, ymm14
    vpor ymm0, ymm0, ymm1
    vpmaddubsw ymm0, ymm0, [rdi + 128 * n + 32]
    vpshufb ymm1, ymm10, [c_shuf6 + 32]
    vpmaddwd ymm0, ymm0, ymm1
    vpaddd ymm11, ymm11, ymm0
    ; 64-95: high nibbles of A, bits 4-5
    vpsrlw ymm0, ymm12, 4
    vpand ymm0, ymm0, ymm15
    vpand ymm1, ymm5, ymm14
    vpor ymm0, ymm0, ymm1
    vpmaddubsw ymm0, ymm0, [rdi + 128 * n + 64]
    vpshufb ymm1, ymm10, [c_shuf6 + 64]
    vpmaddwd ymm0, ymm0, ymm1
    vpaddd ymm11, ymm11, ymm0
    ; 96-127: high nibbles of B, bits 6-7
    vpsrlw ymm0, ymm13, 4
    vpand ymm0, ymm0, ymm15
    vpsrlw ymm1, ymm5, 2
    vpand ymm1, ymm1, ymm14
    vpor ymm0, ymm0, ymm1
    vpmaddubsw ymm0, ymm0, [rdi + 128 * n + 96]
    vpshufb ymm1, ymm10, [c_shuf6 + 96]
    vpmaddwd ymm0, ymm0, ymm1
    vpaddd ymm11, ymm11, ymm0
%assign n n + 1
%endrep
    vpsubd ymm11, ymm11, ymm6
    vcvtdq2ps ymm11, ymm11
    vfmadd231ps ymm7, ymm11, ymm9
    add rsi, 210
    add rdi, 256
    add r9, 4
    add r10, 32
    dec r8d
    jnz .b
    HSUM 7
    ret

; Q3_K: blocks of 256 = 32 bytes of high bits (hmask), 64 bytes of low
; 2 bits, 12 bytes of 16 packed 6-bit scales (minus 32), one half-float
; scale. A value is its 2 low bits, minus 4 when its high bit is clear:
; computed as (low | high << 2) - 4. The scales are laid out as Q6_K's (two
; per 32 values), so c_shuf6 spreads them the same way.
k_q3k:
    mov r8d, ecx
    shr r8d, 8                  ; blocks
    lea r9, [rdi + rcx]         ; activation scales
    lea r10, [r9 + r8 * 4]      ; activation sums of 16
    vmovdqu ymm15, [c_03]
    vmovdqu ymm14, [c_04]
    vxorps ymm7, ymm7, ymm7
.b:
    movzx eax, word [rsi + 108]
    vmovd xmm0, eax
    vcvtph2ps xmm0, xmm0
    vmulss xmm0, xmm0, [r9]
    vbroadcastss ymm9, xmm0
    call q3k_sc                 ; XMM8 = the 16 scales (signed bytes)
    vpmovsxbw ymm8, xmm8
    vpmaddwd ymm6, ymm8, [r10]  ; minus 4 x sum of each 16, scaled
    vpslld ymm6, ymm6, 2
    vpxor xmm11, xmm11, xmm11
    vmovdqu ymm5, [rsi]         ; high bits
%assign n 0
%rep 2
%if n = 0
    vpermq ymm10, ymm8, 0x44
%else
    vpermq ymm10, ymm8, 0xEE
%endif
    vmovdqu ymm12, [rsi + 32 + 32 * n]
%assign j 0
%rep 4
%if j = 0
    vpand ymm0, ymm12, ymm15
%else
    vpsrlw ymm0, ymm12, 2 * j
    vpand ymm0, ymm0, ymm15
%endif
%assign sh 4 * n + j            ; this group's high bit, moved to bit 2
%if sh < 2
    vpsllw ymm1, ymm5, 2 - sh
    vpand ymm1, ymm1, ymm14
%elif sh = 2
    vpand ymm1, ymm5, ymm14
%else
    vpsrlw ymm1, ymm5, sh - 2
    vpand ymm1, ymm1, ymm14
%endif
    vpor ymm0, ymm0, ymm1
    vpmaddubsw ymm0, ymm0, [rdi + 128 * n + 32 * j]
    vpshufb ymm1, ymm10, [c_shuf6 + 32 * j]
    vpmaddwd ymm0, ymm0, ymm1
    vpaddd ymm11, ymm11, ymm0
%assign j j + 1
%endrep
%assign n n + 1
%endrep
    vpsubd ymm11, ymm11, ymm6
    vcvtdq2ps ymm11, ymm11
    vfmadd231ps ymm7, ymm11, ymm9
    add rsi, 110
    add rdi, 256
    add r9, 4
    add r10, 32
    dec r8d
    jnz .b
    HSUM 7
    ret

; RSI = Q3_K block -> XMM8 = its 16 scales as signed bytes (6-bit, minus 32),
; unpacked as llama.cpp does. Changes RAX, RBX, RCX, RDX, R11.
q3k_sc:
    mov eax, [rsi + 96]
    mov edx, [rsi + 100]
    mov r11d, [rsi + 104]
    mov ebx, eax                ; scales 0-3
    and ebx, 0x0F0F0F0F
    mov ecx, r11d
    and ecx, 0x03030303
    shl ecx, 4
    or ebx, ecx
    vmovd xmm8, ebx
    mov ebx, edx                ; 4-7
    and ebx, 0x0F0F0F0F
    mov ecx, r11d
    shr ecx, 2
    and ecx, 0x03030303
    shl ecx, 4
    or ebx, ecx
    vpinsrd xmm8, xmm8, ebx, 1
    shr eax, 4                  ; 8-11
    and eax, 0x0F0F0F0F
    mov ecx, r11d
    shr ecx, 4
    and ecx, 0x03030303
    shl ecx, 4
    or eax, ecx
    vpinsrd xmm8, xmm8, eax, 2
    shr edx, 4                  ; 12-15
    and edx, 0x0F0F0F0F
    shr r11d, 6
    and r11d, 0x03030303
    shl r11d, 4
    or edx, r11d
    vpinsrd xmm8, xmm8, edx, 3
    vpsubb xmm8, xmm8, [c_04 + 32]      ; minus 32
    ret

; F32 rows (the expert router): RDI = float activations
k_f32:
    vxorps ymm2, ymm2, ymm2
    vxorps ymm3, ymm3, ymm3
    vxorps ymm4, ymm4, ymm4
    vxorps ymm5, ymm5, ymm5
    shr ecx, 5
.l:
    vmovups ymm0, [rsi]
    vfmadd231ps ymm2, ymm0, [rdi]
    vmovups ymm0, [rsi + 32]
    vfmadd231ps ymm3, ymm0, [rdi + 32]
    vmovups ymm0, [rsi + 64]
    vfmadd231ps ymm4, ymm0, [rdi + 64]
    vmovups ymm0, [rsi + 96]
    vfmadd231ps ymm5, ymm0, [rdi + 96]
    add rsi, 128
    add rdi, 128
    dec ecx
    jnz .l
    vaddps ymm2, ymm2, ymm3
    vaddps ymm4, ymm4, ymm5
    vaddps ymm2, ymm2, ymm4
    HSUM 2
    ret

; =============================================================================
;  Vector helpers
; =============================================================================

; RCX = out, RDX = in, R8 = weights, R9D = n: RMS norm
rmsnorm:
    vxorps ymm2, ymm2, ymm2
    xor eax, eax
.s:
    vmovups ymm0, [rdx + rax * 4]
    vfmadd231ps ymm2, ymm0, ymm0
    add eax, 8
    cmp eax, r9d
    jb .s
    HSUM 2
    vcvtsi2ss xmm1, xmm1, r9d
    vdivss xmm0, xmm0, xmm1
    vaddss xmm0, xmm0, [g_hp + HP_EPS]
    vsqrtss xmm0, xmm0, xmm0
    vmovss xmm1, [c_one]
    vdivss xmm0, xmm1, xmm0
    vbroadcastss ymm2, xmm0
    xor eax, eax
.m:
    vmulps ymm0, ymm2, [rdx + rax * 4]
    vmulps ymm0, ymm0, [r8 + rax * 4]
    vmovups [rcx + rax * 4], ymm0
    add eax, 8
    cmp eax, r9d
    jb .m
    ret

; RCX += RDX, R8D floats
vec_add:
    xor eax, eax
.l:
    vmovups ymm0, [rcx + rax * 4]
    vaddps ymm0, ymm0, [rdx + rax * 4]
    vmovups [rcx + rax * 4], ymm0
    add eax, 8
    cmp eax, r8d
    jb .l
    ret

; RCX = Q8_K out, RDX = floats, R8D = n (a multiple of 256)
quant:
    push rbx
    push rsi
    push rdi
    mov rdi, rcx                ; values
    mov r9d, r8d
    shr r9d, 8                  ; blocks
    lea r10, [rcx + r8]         ; scales
    lea r11, [r10 + r9 * 4]     ; sums
    mov rsi, rdx
    vmovdqu ymm6, [c_perm]
.b:
    vxorps ymm0, ymm0, ymm0
    xor eax, eax
.mx:
    vmovups ymm1, [rsi + rax * 4]
    vandps ymm1, ymm1, [c_abs]
    vmaxps ymm0, ymm0, ymm1
    add eax, 8
    cmp eax, 256
    jb .mx
    vextractf128 xmm1, ymm0, 1
    vmaxps xmm0, xmm0, xmm1
    vmovhlps xmm1, xmm0, xmm0
    vmaxps xmm0, xmm0, xmm1
    vmovshdup xmm1, xmm0
    vmaxss xmm0, xmm0, xmm1     ; largest |x|
    vxorps xmm5, xmm5, xmm5
    vxorps xmm2, xmm2, xmm2
    vucomiss xmm0, xmm2
    je .z
    vdivss xmm2, xmm0, [c_127]  ; scale
    vmovss xmm5, [c_127]
    vdivss xmm5, xmm5, xmm0
.z:
    vmovss [r10], xmm2
    vbroadcastss ymm5, xmm5
    xor eax, eax
.q:
    vmulps ymm0, ymm5, [rsi + rax * 4]
    vmulps ymm1, ymm5, [rsi + rax * 4 + 32]
    vmulps ymm2, ymm5, [rsi + rax * 4 + 64]
    vmulps ymm3, ymm5, [rsi + rax * 4 + 96]
    vcvtps2dq ymm0, ymm0
    vcvtps2dq ymm1, ymm1
    vcvtps2dq ymm2, ymm2
    vcvtps2dq ymm3, ymm3
    vpackssdw ymm0, ymm0, ymm1
    vpackssdw ymm2, ymm2, ymm3
    vpacksswb ymm0, ymm0, ymm2
    vpermd ymm0, ymm6, ymm0
    vmovdqu [rdi + rax], ymm0
    add eax, 32
    cmp eax, 256
    jb .q
    xor ecx, ecx                ; sums of 16
.g:
    xor edx, edx
    xor ebx, ebx
.gs:
    movsx eax, byte [rdi + rbx]
    add edx, eax
    inc ebx
    cmp ebx, 16
    jb .gs
    mov [r11 + rcx * 2], dx
    add rdi, 16
    inc ecx
    cmp ecx, 16
    jb .g
    add rsi, 1024
    add r10, 4
    add r11, 32
    dec r9d
    jnz .b
    pop rdi
    pop rsi
    pop rbx
    ret

; YMM0 = x -> YMM0 = e^x (uses YMM1-3)
vexp8:
    vminps ymm0, ymm0, [c_exp_hi]
    vmaxps ymm0, ymm0, [c_exp_lo]
    vmulps ymm1, ymm0, [c_log2e]
    vroundps ymm1, ymm1, 0
    vfnmadd231ps ymm0, ymm1, [c_ln2hi]
    vfnmadd231ps ymm0, ymm1, [c_ln2lo]
    vmovups ymm2, [c_p0]
    vfmadd213ps ymm2, ymm0, [c_p1]
    vfmadd213ps ymm2, ymm0, [c_p2]
    vfmadd213ps ymm2, ymm0, [c_p3]
    vfmadd213ps ymm2, ymm0, [c_p4]
    vfmadd213ps ymm2, ymm0, [c_p5]
    vmulps ymm3, ymm0, ymm0
    vfmadd213ps ymm2, ymm3, ymm0
    vaddps ymm2, ymm2, [c_one8]
    vcvtps2dq ymm1, ymm1
    vpaddd ymm1, ymm1, [c_127i]
    vpslld ymm1, ymm1, 23
    vmulps ymm0, ymm2, ymm1
    ret

; RCX = gate (becomes silu(gate) * up), RDX = up, R8D = n
silu_mul:
    xor r9d, r9d
.l:
    vmovups ymm4, [rcx + r9 * 4]
    vxorps ymm0, ymm4, [c_sign]
    call vexp8                  ; e^-g
    vaddps ymm0, ymm0, [c_one8]
    vdivps ymm4, ymm4, ymm0
    vmulps ymm4, ymm4, [rdx + r9 * 4]
    vmovups [rcx + r9 * 4], ymm4
    add r9d, 8
    cmp r9d, r8d
    jb .l
    ret

; RCX = out floats, RDX = row, R8D = type, R9D = n
dequant_row:
    push rbx
    push rsi
    push rdi
    push r12
    push r13
    mov rdi, rcx
    mov rsi, rdx
    cmp r8d, GT_F32
    je .f32
    cmp r8d, GT_F16
    je .f16
    cmp r8d, GT_Q6_K
    je .q6
    cmp r8d, GT_Q3_K
    je .q3
    ; Q4_K
    mov r12d, r9d
    shr r12d, 8
.q4b:
    movzx eax, word [rsi]
    vmovd xmm0, eax
    vcvtph2ps xmm4, xmm0        ; d
    movzx eax, word [rsi + 2]
    vmovd xmm0, eax
    vcvtph2ps xmm5, xmm0        ; dmin
    xor r13d, r13d              ; sub-block pair 0-3
.q4j:
    lea ecx, [r13d * 2]
    call q4k_sm                 ; ECX = sub-block -> EAX scale, EDX minimum
    vcvtsi2ss xmm0, xmm0, eax
    vmulss xmm6, xmm0, xmm4
    vcvtsi2ss xmm0, xmm0, edx
    vmulss xmm7, xmm0, xmm5
    inc ecx
    call q4k_sm
    vcvtsi2ss xmm0, xmm0, eax
    vmulss xmm8, xmm0, xmm4
    vcvtsi2ss xmm0, xmm0, edx
    vmulss xmm9, xmm0, xmm5
    mov eax, r13d
    shl eax, 5
    lea rbx, [rsi + 16 + rax]
    xor ecx, ecx
.q4l:
    movzx eax, byte [rbx + rcx]
    mov edx, eax
    and eax, 15
    shr edx, 4
    vcvtsi2ss xmm0, xmm0, eax
    vmulss xmm0, xmm0, xmm6
    vsubss xmm0, xmm0, xmm7
    vmovss [rdi + rcx * 4], xmm0
    vcvtsi2ss xmm0, xmm0, edx
    vmulss xmm0, xmm0, xmm8
    vsubss xmm0, xmm0, xmm9
    vmovss [rdi + rcx * 4 + 128], xmm0
    inc ecx
    cmp ecx, 32
    jb .q4l
    add rdi, 256
    inc r13d
    cmp r13d, 4
    jb .q4j
    add rsi, 144
    dec r12d
    jnz .q4b
    jmp .r
.q6:
    mov r12d, r9d
    shr r12d, 8
.q6b:
    movzx eax, word [rsi + 208]
    vmovd xmm0, eax
    vcvtph2ps xmm4, xmm0
    xor r13d, r13d              ; half
.q6n:
    mov eax, r13d
    shl eax, 6
    lea r8, [rsi + rax]         ; ql
    mov eax, r13d
    shl eax, 5
    lea r9, [rsi + 128 + rax]   ; qh
    mov eax, r13d
    shl eax, 3
    lea r10, [rsi + 192 + rax]  ; scales
    xor ecx, ecx
.q6l:
    mov ebx, ecx
    shr ebx, 4                  ; l / 16
    movzx r11d, byte [r9 + rcx] ; qh
    ; q1
    movzx eax, byte [r8 + rcx]
    and eax, 15
    mov edx, r11d
    and edx, 3
    shl edx, 4
    or eax, edx
    sub eax, 32
    movsx edx, byte [r10 + rbx]
    imul eax, edx
    vcvtsi2ss xmm0, xmm0, eax
    vmulss xmm0, xmm0, xmm4
    vmovss [rdi + rcx * 4], xmm0
    ; q2
    movzx eax, byte [r8 + rcx + 32]
    and eax, 15
    mov edx, r11d
    shr edx, 2
    and edx, 3
    shl edx, 4
    or eax, edx
    sub eax, 32
    movsx edx, byte [r10 + rbx + 2]
    imul eax, edx
    vcvtsi2ss xmm0, xmm0, eax
    vmulss xmm0, xmm0, xmm4
    vmovss [rdi + rcx * 4 + 128], xmm0
    ; q3
    movzx eax, byte [r8 + rcx]
    shr eax, 4
    mov edx, r11d
    shr edx, 4
    and edx, 3
    shl edx, 4
    or eax, edx
    sub eax, 32
    movsx edx, byte [r10 + rbx + 4]
    imul eax, edx
    vcvtsi2ss xmm0, xmm0, eax
    vmulss xmm0, xmm0, xmm4
    vmovss [rdi + rcx * 4 + 256], xmm0
    ; q4
    movzx eax, byte [r8 + rcx + 32]
    shr eax, 4
    mov edx, r11d
    shr edx, 6
    shl edx, 4
    or eax, edx
    sub eax, 32
    movsx edx, byte [r10 + rbx + 6]
    imul eax, edx
    vcvtsi2ss xmm0, xmm0, eax
    vmulss xmm0, xmm0, xmm4
    vmovss [rdi + rcx * 4 + 384], xmm0
    inc ecx
    cmp ecx, 32
    jb .q6l
    add rdi, 512
    inc r13d
    cmp r13d, 2
    jb .q6n
    add rsi, 210
    dec r12d
    jnz .q6b
    jmp .r
.q3:
    mov r12d, r9d
    shr r12d, 8
    sub rsp, 16
.q3b:
    movzx eax, word [rsi + 108]
    vmovd xmm0, eax
    vcvtph2ps xmm4, xmm0        ; d
    call q3k_sc
    vmovdqu [rsp], xmm8
    xor r13d, r13d              ; group 0-7: n = r13 / 4, j = r13 % 4
.q3g:
    mov ecx, r13d
    and ecx, 3
    add ecx, ecx                ; shift of the low bits: 2j
    mov r10d, r13d
    shr r10d, 2
    shl r10d, 5
    lea r8, [rsi + 32 + r10]    ; low bits of this half
    xor r9d, r9d                ; l
.q3l:
    movzx eax, byte [r8 + r9]
    shr eax, cl
    and eax, 3
    movzx edx, byte [rsi + r9]  ; high bit r13 of hmask[l]
    push rcx
    mov ecx, r13d
    shr edx, cl
    pop rcx
    test edx, 1
    jnz .q3h
    sub eax, 4
.q3h:
    mov edx, r13d               ; scale: 2 x group + l / 16
    add edx, edx
    mov r10d, r9d
    shr r10d, 4
    add edx, r10d
    movsx edx, byte [rsp + rdx]
    imul eax, edx
    vcvtsi2ss xmm0, xmm0, eax
    vmulss xmm0, xmm0, xmm4
    vmovss [rdi + r9 * 4], xmm0
    inc r9d
    cmp r9d, 32
    jb .q3l
    add rdi, 128
    inc r13d
    cmp r13d, 8
    jb .q3g
    add rsi, 110
    dec r12d
    jnz .q3b
    add rsp, 16
    jmp .r
.f16:
    xor eax, eax
.f16l:
    vcvtph2ps ymm0, [rsi + rax * 2]
    vmovups [rdi + rax * 4], ymm0
    add eax, 8
    cmp eax, r9d
    jb .f16l
    jmp .r
.f32:
    mov ecx, r9d
    rep movsd
.r:
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbx
    ret

; RSI = Q4_K block, ECX = sub-block 0-7 -> EAX = scale, EDX = minimum
q4k_sm:
    cmp ecx, 4
    jae .hi
    movzx eax, byte [rsi + 4 + rcx]
    and eax, 63
    movzx edx, byte [rsi + 8 + rcx]
    and edx, 63
    ret
.hi:
    push rbx
    movzx eax, byte [rsi + 8 + rcx]     ; scales[j + 4]
    mov edx, eax
    and eax, 15
    shr edx, 4
    movzx ebx, byte [rsi + rcx]         ; scales[j - 4]
    shr ebx, 6
    shl ebx, 4
    or eax, ebx
    movzx ebx, byte [rsi + 4 + rcx]     ; scales[j]
    shr ebx, 6
    shl ebx, 4
    or edx, ebx
    pop rbx
    ret

; cos / sin of position EDX x each frequency
rope_prep:
    mov [g_tmpi], edx
    xor eax, eax
    lea rcx, [g_freq]
    lea r8, [g_cos]
    lea r9, [g_sin]
.l:
    fild dword [g_tmpi]
    fmul dword [rcx + rax * 4]
    fsincos
    fstp dword [r8 + rax * 4]
    fstp dword [r9 + rax * 4]
    inc eax
    cmp eax, 64
    jb .l
    ret

; RCX = vectors (128 floats each), EDX = how many: rotate pairs (i, i + 64)
rope:
.h:
    xor eax, eax
.l:
    vmovups ymm0, [rcx + rax * 4]           ; x0
    vmovups ymm1, [rcx + rax * 4 + 256]     ; x1
    lea r8, [g_cos]
    vmovups ymm2, [r8 + rax * 4]
    lea r8, [g_sin]
    vmovups ymm3, [r8 + rax * 4]
    vmulps ymm4, ymm0, ymm2
    vfnmadd231ps ymm4, ymm1, ymm3           ; x0 c - x1 s
    vmulps ymm5, ymm0, ymm3
    vfmadd231ps ymm5, ymm1, ymm2            ; x0 s + x1 c
    vmovups [rcx + rax * 4], ymm4
    vmovups [rcx + rax * 4 + 256], ymm5
    add eax, 8
    cmp eax, 64
    jb .l
    add rcx, 512
    dec edx
    jnz .h
    ret

; RCX = half floats out, RDX = floats, R8D = n
to_half:
    xor eax, eax
.l:
    vmovups ymm0, [rdx + rax * 4]
    vcvtps2ph [rcx + rax * 2], ymm0, 0
    add eax, 8
    cmp eax, r8d
    jb .l
    ret

; =============================================================================
;  Attention for one head (a job item); the scores are kept per head
; =============================================================================
job_att:                        ; ECX = head
    PROLOG
    mov r12d, ecx
    mov eax, ecx
    xor edx, edx
    div dword [att_group]       ; key/value head
    shl eax, 8                  ; * 128 halves
    mov rsi, [att_k]
    add rsi, rax
    mov rdi, [att_v]
    add rdi, rax
    mov eax, r12d
    shl eax, 9
    mov rbx, [g_p_q]
    add rbx, rax                ; query
    mov eax, [g_sstride]
    imul eax, r12d
    mov r13, [g_p_scores]
    add r13, rax
    mov r14d, [att_n]
    mov ebp, [g_kvrow]
    ; scores
    vmovss xmm14, [c_mbig]
    xor ecx, ecx
    mov r8, rsi
.s:
    vcvtph2ps ymm0, [r8]
    vcvtph2ps ymm1, [r8 + 16]
    vmulps ymm2, ymm0, [rbx]
    vmulps ymm3, ymm1, [rbx + 32]
%assign i 1
%rep 7
    vcvtph2ps ymm0, [r8 + 32 * i]
    vcvtph2ps ymm1, [r8 + 32 * i + 16]
    vfmadd231ps ymm2, ymm0, [rbx + 64 * i]
    vfmadd231ps ymm3, ymm1, [rbx + 64 * i + 32]
%assign i i + 1
%endrep
    vaddps ymm2, ymm2, ymm3
    HSUM 2
    vmulss xmm0, xmm0, [g_attscale]
    vmovss [r13 + rcx * 4], xmm0
    vmaxss xmm14, xmm14, xmm0
    add r8, rbp
    inc ecx
    cmp ecx, r14d
    jb .s
    ; softmax
    mov eax, [c_mbig]
%assign i 0
%rep 8
    mov [r13 + rcx * 4 + 4 * i], eax
%assign i i + 1
%endrep
    vbroadcastss ymm13, xmm14
    vxorps ymm12, ymm12, ymm12
    xor ecx, ecx
.e:
    vmovups ymm0, [r13 + rcx * 4]
    vsubps ymm0, ymm0, ymm13
    call vexp8
    vmovups [r13 + rcx * 4], ymm0
    vaddps ymm12, ymm12, ymm0
    add ecx, 8
    cmp ecx, r14d
    jb .e
    HSUM 12
    vmovss xmm1, [c_one]
    vdivss xmm0, xmm1, xmm0
    vbroadcastss ymm13, xmm0
    ; weighted sum of the values, 64 dimensions at a time
    mov r15, [g_p_att]
    mov eax, r12d
    shl eax, 9
    add r15, rax
    vxorps ymm4, ymm4, ymm4
    vxorps ymm5, ymm5, ymm5
    vxorps ymm6, ymm6, ymm6
    vxorps ymm7, ymm7, ymm7
    vxorps ymm8, ymm8, ymm8
    vxorps ymm9, ymm9, ymm9
    vxorps ymm10, ymm10, ymm10
    vxorps ymm11, ymm11, ymm11
    lea r8, [rdi + 0]
    xor ecx, ecx
.v0:
    vbroadcastss ymm12, [r13 + rcx * 4]
    vcvtph2ps ymm0, [r8 + 0]
    vfmadd231ps ymm4, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 16]
    vfmadd231ps ymm5, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 32]
    vfmadd231ps ymm6, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 48]
    vfmadd231ps ymm7, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 64]
    vfmadd231ps ymm8, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 80]
    vfmadd231ps ymm9, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 96]
    vfmadd231ps ymm10, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 112]
    vfmadd231ps ymm11, ymm0, ymm12
    add r8, rbp
    inc ecx
    cmp ecx, r14d
    jb .v0
    vmulps ymm0, ymm4, ymm13
    vmovups [r15 + 0], ymm0
    vmulps ymm0, ymm5, ymm13
    vmovups [r15 + 32], ymm0
    vmulps ymm0, ymm6, ymm13
    vmovups [r15 + 64], ymm0
    vmulps ymm0, ymm7, ymm13
    vmovups [r15 + 96], ymm0
    vmulps ymm0, ymm8, ymm13
    vmovups [r15 + 128], ymm0
    vmulps ymm0, ymm9, ymm13
    vmovups [r15 + 160], ymm0
    vmulps ymm0, ymm10, ymm13
    vmovups [r15 + 192], ymm0
    vmulps ymm0, ymm11, ymm13
    vmovups [r15 + 224], ymm0
    vxorps ymm4, ymm4, ymm4
    vxorps ymm5, ymm5, ymm5
    vxorps ymm6, ymm6, ymm6
    vxorps ymm7, ymm7, ymm7
    vxorps ymm8, ymm8, ymm8
    vxorps ymm9, ymm9, ymm9
    vxorps ymm10, ymm10, ymm10
    vxorps ymm11, ymm11, ymm11
    lea r8, [rdi + 128]
    xor ecx, ecx
.v1:
    vbroadcastss ymm12, [r13 + rcx * 4]
    vcvtph2ps ymm0, [r8 + 0]
    vfmadd231ps ymm4, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 16]
    vfmadd231ps ymm5, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 32]
    vfmadd231ps ymm6, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 48]
    vfmadd231ps ymm7, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 64]
    vfmadd231ps ymm8, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 80]
    vfmadd231ps ymm9, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 96]
    vfmadd231ps ymm10, ymm0, ymm12
    vcvtph2ps ymm0, [r8 + 112]
    vfmadd231ps ymm11, ymm0, ymm12
    add r8, rbp
    inc ecx
    cmp ecx, r14d
    jb .v1
    vmulps ymm0, ymm4, ymm13
    vmovups [r15 + 256], ymm0
    vmulps ymm0, ymm5, ymm13
    vmovups [r15 + 288], ymm0
    vmulps ymm0, ymm6, ymm13
    vmovups [r15 + 320], ymm0
    vmulps ymm0, ymm7, ymm13
    vmovups [r15 + 352], ymm0
    vmulps ymm0, ymm8, ymm13
    vmovups [r15 + 384], ymm0
    vmulps ymm0, ymm9, ymm13
    vmovups [r15 + 416], ymm0
    vmulps ymm0, ymm10, ymm13
    vmovups [r15 + 448], ymm0
    vmulps ymm0, ymm11, ymm13
    vmovups [r15 + 480], ymm0
    EPILOG
    ret

; =============================================================================
;  One step of the model
; =============================================================================
EXPORT llm_eval
llm_eval:                       ; ECX token, EDX position -> RAX logits
    PROLOG
    xor eax, eax
    cmp edx, [g_nctx]
    jae .ret
    cmp ecx, [g_nvocab]
    jae .ret
    mov [ev_pos], edx
    mov rax, [g_p_hist]
    mov [rax + rdx * 4], ecx
    ; embedding row
    mov eax, ecx
    imul rax, [g_gslots + 8]
    mov rdx, [g_gslots]
    add rdx, rax
    mov rcx, [g_p_x]
    mov r8d, [g_gslots + 24]
    mov r9d, [g_hp + HP_NEMBD]
    call dequant_row
    mov edx, [ev_pos]
    call rope_prep
    xor r12d, r12d
.layer:
    cmp r12d, [g_hp + HP_NLAYER]
    jae .final
    imul ebx, r12d, LAYER_BYTES
    lea rax, [g_layers]
    add rbx, rax                ; this layer's slots
    ; ---- attention ----
    mov rcx, [g_p_xn]
    mov rdx, [g_p_x]
    mov r8, [rbx + S_ATTN_NORM * SLOT]
    mov r9d, [g_hp + HP_NEMBD]
    call rmsnorm
    mov rcx, [g_p_acta]
    mov rdx, [g_p_xn]
    mov r8d, [g_hp + HP_NEMBD]
    call quant
    mov rax, [g_p_xn]
    mov [mv_f32], rax
    call mv_reset
    lea rcx, [rbx + S_Q * SLOT]
    xor edx, edx
    mov r8, [g_p_acta]
    mov r9, [g_p_q]
    call mv_add
    lea rcx, [rbx + S_K * SLOT]
    xor edx, edx
    mov r8, [g_p_acta]
    mov r9, [g_p_k]
    call mv_add
    lea rcx, [rbx + S_V * SLOT]
    xor edx, edx
    mov r8, [g_p_acta]
    mov r9, [g_p_v]
    call mv_add
    call mv_run
    ; biases (qwen2)
    cmp dword [rbx + S_QB * SLOT + 16], 0
    je .nb
    mov rcx, [g_p_q]
    mov rdx, [rbx + S_QB * SLOT]
    mov r8d, [g_hp + HP_NHEAD]
    shl r8d, 7
    call vec_add
    mov rcx, [g_p_k]
    mov rdx, [rbx + S_KB * SLOT]
    mov r8d, [g_hp + HP_NHEADKV]
    shl r8d, 7
    cmp dword [rbx + S_KB * SLOT + 16], 0
    je .nb
    call vec_add
    mov rcx, [g_p_v]
    mov rdx, [rbx + S_VB * SLOT]
    mov r8d, [g_hp + HP_NHEADKV]
    shl r8d, 7
    cmp dword [rbx + S_VB * SLOT + 16], 0
    je .nb
    call vec_add
.nb:
    ; per-head norms (qwen3)
    cmp dword [rbx + S_QNORM * SLOT + 16], 0
    je .nn
    mov r13, [g_p_q]
    mov r14d, [g_hp + HP_NHEAD]
.qn:
    mov rcx, r13
    mov rdx, r13
    mov r8, [rbx + S_QNORM * SLOT]
    mov r9d, 128
    call rmsnorm
    add r13, 512
    dec r14d
    jnz .qn
    mov r13, [g_p_k]
    mov r14d, [g_hp + HP_NHEADKV]
.kn:
    mov rcx, r13
    mov rdx, r13
    mov r8, [rbx + S_KNORM * SLOT]
    mov r9d, 128
    call rmsnorm
    add r13, 512
    dec r14d
    jnz .kn
.nn:
    mov rcx, [g_p_q]
    mov edx, [g_hp + HP_NHEAD]
    call rope
    mov rcx, [g_p_k]
    mov edx, [g_hp + HP_NHEADKV]
    call rope
    ; into the cache
    mov rax, [g_kvlayer]
    imul rax, r12
    add rax, [g_p_kv]
    mov [att_k], rax
    mov rcx, rax
    add rax, [g_kvhalf]
    mov [att_v], rax
    mov eax, [ev_pos]
    imul eax, [g_kvrow]
    add rcx, rax
    push rcx
    mov rdx, [g_p_k]
    mov r8d, [g_hp + HP_NHEADKV]
    shl r8d, 7
    call to_half
    pop rcx
    add rcx, [g_kvhalf]
    mov rdx, [g_p_v]
    mov r8d, [g_hp + HP_NHEADKV]
    shl r8d, 7
    call to_half
    mov eax, [ev_pos]
    inc eax
    mov [att_n], eax
    mov eax, [g_hp + HP_NHEAD]
    xor edx, edx
    div dword [g_hp + HP_NHEADKV]
    mov [att_group], eax
    lea rcx, [job_att]
    mov edx, [g_hp + HP_NHEAD]
    call run_job
    ; output projection
    mov rcx, [g_p_actb]
    mov rdx, [g_p_att]
    mov r8d, [g_hp + HP_NHEAD]
    shl r8d, 7
    call quant
    mov rax, [g_p_att]
    mov [mv_f32], rax
    call mv_reset
    lea rcx, [rbx + S_O * SLOT]
    xor edx, edx
    mov r8, [g_p_actb]
    mov r9, [g_p_tmp]
    call mv_add
    call mv_run
    mov rcx, [g_p_x]
    mov rdx, [g_p_tmp]
    mov r8d, [g_hp + HP_NEMBD]
    call vec_add
    ; ---- feed-forward ----
    mov rcx, [g_p_xn]
    mov rdx, [g_p_x]
    mov r8, [rbx + S_FFN_NORM * SLOT]
    mov r9d, [g_hp + HP_NEMBD]
    call rmsnorm
    mov rcx, [g_p_acta]
    mov rdx, [g_p_xn]
    mov r8d, [g_hp + HP_NEMBD]
    call quant
    mov rax, [g_p_xn]
    mov [mv_f32], rax
    cmp dword [g_arch], 1
    jne .dense
    call ffn_moe
    jmp .ffd
.dense:
    call ffn_dense
.ffd:
    mov rax, [g_dbg]            ; testing: keep each layer's output
    test rax, rax
    jz .nd
    mov rdi, rax
    mov eax, [g_hp + HP_NEMBD]
    imul eax, r12d
    lea rdi, [rdi + rax * 4]
    mov rsi, [g_p_x]
    mov ecx, [g_hp + HP_NEMBD]
    rep movsd
.nd:
    inc r12d
    jmp .layer
.final:
    mov rax, [g_p_logits]
    cmp byte [ev_nologits], 0   ; a prompt token whose logits nobody reads
    jne .ret
    mov rcx, [g_p_xn]
    mov rdx, [g_p_x]
    mov r8, [g_gslots + SLOT]
    mov r9d, [g_hp + HP_NEMBD]
    call rmsnorm
    mov rcx, [g_p_acta]
    mov rdx, [g_p_xn]
    mov r8d, [g_hp + HP_NEMBD]
    call quant
    mov rax, [g_p_xn]
    mov [mv_f32], rax
    call mv_reset
    lea rcx, [g_gslots + 2 * SLOT]
    xor edx, edx
    mov r8, [g_p_acta]
    mov r9, [g_p_logits]
    call mv_add
    call mv_run
    mov rax, [g_p_logits]
.ret:
    EPILOG
    ret

; RBX = layer slots: mixture of experts. xn / acta hold the normed input.
ffn_moe:
    push r12
    push r13
    push r14
    call mv_reset               ; router (F32)
    lea rcx, [rbx + S_ROUTER * SLOT]
    xor edx, edx
    mov r8, [g_p_acta]
    mov r9, [g_p_router]
    call mv_add
    call mv_run
    ; softmax weights of the top experts: e^(l - max) / sum over the chosen
    mov rsi, [g_p_router]
    mov ecx, [g_hp + HP_NEXP]
    vmovss xmm0, [c_mbig]
    xor eax, eax
.mx:
    vmaxss xmm0, xmm0, [rsi + rax * 4]
    inc eax
    cmp eax, ecx
    jb .mx
    vmovss [moe_max], xmm0
    xor r12d, r12d              ; choice
.pick:
    cmp r12d, [g_hp + HP_NEXPUSED]
    jae .picked
    vmovss xmm0, [c_mbig]
    xor eax, eax
    xor edx, edx
.pl:
    vucomiss xmm0, [rsi + rax * 4]
    jae .pn
    vmovss xmm0, [rsi + rax * 4]
    mov edx, eax
.pn:
    inc eax
    cmp eax, ecx
    jb .pl
    lea rax, [moe_e]
    mov [rax + r12 * 4], edx
    vsubss xmm0, xmm0, [moe_max]
    lea rax, [moe_w]
    vmovss [rax + r12 * 4], xmm0
    mov eax, [c_mbig]           ; not again
    mov [rsi + rdx * 4], eax
    inc r12d
    jmp .pick
.picked:
    mov eax, [c_mbig]           ; unused weights -> e^-big = 0
    mov ecx, r12d
.pad:
    cmp ecx, 8
    jae .padd
    lea rdx, [moe_w]
    mov [rdx + rcx * 4], eax
    inc ecx
    jmp .pad
.padd:
    vmovups ymm0, [moe_w]
    call vexp8
    vmovups [moe_w], ymm0
    HSUM 0
    vmovss xmm1, [c_one]
    vdivss xmm0, xmm1, xmm0
    vbroadcastss ymm1, xmm0
    vmulps ymm0, ymm1, [moe_w]
    vmovups [moe_w], ymm0
    ; gate and up projections of every chosen expert
    call mv_reset
    xor r12d, r12d
.gu:
    cmp r12d, [g_hp + HP_NEXPUSED]
    jae .gud
    mov eax, [g_nffuse]
    imul eax, r12d
    shl rax, 2
    mov r13, rax
    lea rcx, [rbx + S_GATE_E * SLOT]
    lea rdx, [moe_e]
    mov edx, [rdx + r12 * 4]
    mov r8, [g_p_acta]
    mov r9, [g_p_g]
    add r9, r13
    call mv_add
    lea rcx, [rbx + S_UP_E * SLOT]
    lea rdx, [moe_e]
    mov edx, [rdx + r12 * 4]
    mov r8, [g_p_acta]
    mov r9, [g_p_u]
    add r9, r13
    call mv_add
    inc r12d
    jmp .gu
.gud:
    call mv_run
    ; silu(gate) * up, quantised; then the down projections
    call mv_reset
    xor r12d, r12d
.dn:
    cmp r12d, [g_hp + HP_NEXPUSED]
    jae .dnd
    mov eax, [g_nffuse]
    imul eax, r12d
    shl rax, 2
    mov r13, [g_p_g]
    add r13, rax
    mov rcx, r13
    mov rdx, [g_p_u]
    add rdx, rax
    mov r8d, [g_nffuse]
    call silu_mul
    mov rax, [g_hstride]
    imul rax, r12
    mov r14, [g_p_acth]
    add r14, rax
    mov rcx, r14
    mov rdx, r13
    mov r8d, [g_nffuse]
    call quant
    mov [mv_f32], r13
    lea rcx, [rbx + S_DOWN_E * SLOT]
    lea rdx, [moe_e]
    mov edx, [rdx + r12 * 4]
    mov r8, r14
    mov eax, [g_hp + HP_NEMBD]
    imul eax, r12d
    shl rax, 2
    mov r9, [g_p_y]
    add r9, rax
    call mv_add
    inc r12d
    jmp .dn
.dnd:
    call mv_run
    ; x += sum of weight x expert output
    xor r12d, r12d
.cmb:
    cmp r12d, [g_hp + HP_NEXPUSED]
    jae .cd
    lea rax, [moe_w]
    vbroadcastss ymm2, [rax + r12 * 4]
    mov eax, [g_hp + HP_NEMBD]
    imul eax, r12d
    mov rsi, [g_p_y]
    lea rsi, [rsi + rax * 4]
    mov rdi, [g_p_x]
    xor eax, eax
.cl:
    vmovups ymm0, [rdi + rax * 4]
    vfmadd231ps ymm0, ymm2, [rsi + rax * 4]
    vmovups [rdi + rax * 4], ymm0
    add eax, 8
    cmp eax, [g_hp + HP_NEMBD]
    jb .cl
    inc r12d
    jmp .cmb
.cd:
    pop r14
    pop r13
    pop r12
    ret

; RBX = layer slots: an ordinary SwiGLU feed-forward block
ffn_dense:
    call mv_reset
    lea rcx, [rbx + S_GATE * SLOT]
    xor edx, edx
    mov r8, [g_p_acta]
    mov r9, [g_p_g]
    call mv_add
    lea rcx, [rbx + S_UP * SLOT]
    xor edx, edx
    mov r8, [g_p_acta]
    mov r9, [g_p_u]
    call mv_add
    call mv_run
    mov rcx, [g_p_g]
    mov rdx, [g_p_u]
    mov r8d, [g_nffuse]
    call silu_mul
    mov rcx, [g_p_acth]
    mov rdx, [g_p_g]
    mov r8d, [g_nffuse]
    call quant
    mov rax, [g_p_g]
    mov [mv_f32], rax
    call mv_reset
    lea rcx, [rbx + S_DOWN * SLOT]
    xor edx, edx
    mov r8, [g_p_acth]
    mov r9, [g_p_tmp]
    call mv_add
    call mv_run
    mov rcx, [g_p_x]
    mov rdx, [g_p_tmp]
    mov r8d, [g_hp + HP_NEMBD]
    call vec_add
    ret

; =============================================================================
;  Sampling: repetition penalty, top-k, temperature, top-p
; =============================================================================
EXPORT llm_sample
llm_sample:                     ; RCX logits, EDX tokens so far, R8 params
    PROLOG
    mov rbx, rcx
    mov r15, r8
    ; repetition penalty on the recent tokens (each one once)
    vmovss xmm7, [r15 + SP_REPPEN]
    vucomiss xmm7, [c_one]
    je .norep
    vxorps xmm0, xmm0, xmm0
    vucomiss xmm7, xmm0
    jbe .norep
    mov r12d, edx               ; end
    mov r13d, edx
    sub r13d, [r15 + SP_REPLAST]
    jns .rs
    xor r13d, r13d
.rs:
    mov rsi, [g_p_hist]
    mov r14d, r13d              ; start
.rl:
    cmp r13d, r12d
    jae .norep
    mov eax, [rsi + r13 * 4]
    mov ecx, r14d               ; seen earlier in the window?
.rc:
    cmp ecx, r13d
    jae .rp
    cmp [rsi + rcx * 4], eax
    je .rn
    inc ecx
    jmp .rc
.rp:
    cmp eax, [g_nvocab]
    jae .rn
    vmovss xmm0, [rbx + rax * 4]
    vxorps xmm1, xmm1, xmm1
    vucomiss xmm0, xmm1
    jbe .rneg
    vdivss xmm0, xmm0, xmm7
    jmp .rst
.rneg:
    vmulss xmm0, xmm0, xmm7
.rst:
    vmovss [rbx + rax * 4], xmm0
.rn:
    inc r13d
    jmp .rl
.norep:
    ; top-k, kept sorted (largest first)
    mov r12d, [r15 + SP_TOPK]
    cmp r12d, 1
    jge .k1
    mov r12d, 1
.k1:
    cmp r12d, 64
    jle .k2
    mov r12d, 64
.k2:
    vmovss xmm6, [r15 + SP_TEMP]
    vxorps xmm0, xmm0, xmm0
    vucomiss xmm6, xmm0
    ja .k3
    mov r12d, 1
.k3:
    lea rsi, [tk_val]
    lea rdi, [tk_id]
    xor r13d, r13d              ; how many kept
    xor ecx, ecx
.tk:
    cmp ecx, [g_nvocab]
    jae .tkd
    vmovss xmm0, [rbx + rcx * 4]
    cmp r13d, r12d
    jb .ins
    vucomiss xmm0, [rsi + r12 * 4 - 4]
    jbe .tkn
    dec r13d                    ; drop the smallest
.ins:
    mov edx, r13d               ; shift smaller ones down
.sh:
    test edx, edx
    jz .put
    vucomiss xmm0, [rsi + rdx * 4 - 4]
    jbe .put
    mov eax, [rsi + rdx * 4 - 4]
    mov [rsi + rdx * 4], eax
    mov eax, [rdi + rdx * 4 - 4]
    mov [rdi + rdx * 4], eax
    dec edx
    jmp .sh
.put:
    vmovss [rsi + rdx * 4], xmm0
    mov [rdi + rdx * 4], ecx
    inc r13d
.tkn:
    inc ecx
    jmp .tk
.tkd:
    mov eax, [tk_id]
    cmp r13d, 1
    jbe .ret
    ; probabilities e^((l - l0) / T)
    vmovss xmm1, [c_one]
    vdivss xmm1, xmm1, xmm6
    vbroadcastss ymm5, xmm1
    vbroadcastss ymm4, [tk_val]
    xor ecx, ecx
.pp:
    vmovups ymm0, [rsi + rcx * 4]
    vsubps ymm0, ymm0, ymm4
    vmulps ymm0, ymm0, ymm5
    call vexp8
    lea rax, [tk_p]
    vmovups [rax + rcx * 4], ymm0
    add ecx, 8
    cmp ecx, 64
    jb .pp
    lea rsi, [tk_p]
    vxorps xmm0, xmm0, xmm0     ; total
    xor ecx, ecx
.tot:
    vaddss xmm0, xmm0, [rsi + rcx * 4]
    inc ecx
    cmp ecx, r13d
    jb .tot
    vmulss xmm0, xmm0, [r15 + SP_TOPP]  ; keep the smallest set reaching top-p
    vxorps xmm1, xmm1, xmm1
    xor ecx, ecx
.cut:
    vaddss xmm1, xmm1, [rsi + rcx * 4]
    inc ecx
    vucomiss xmm1, xmm0
    jae .cutd
    cmp ecx, r13d
    jb .cut
.cutd:
    mov r13d, ecx               ; candidates; XMM1 = their total
    call rng_float              ; -> XMM0 in [0, 1)
    vmulss xmm0, xmm0, xmm1
    vxorps xmm2, xmm2, xmm2
    xor ecx, ecx
.pick:
    vaddss xmm2, xmm2, [rsi + rcx * 4]
    vucomiss xmm2, xmm0
    ja .got
    inc ecx
    cmp ecx, r13d
    jb .pick
    dec ecx
.got:
    lea rax, [tk_id]
    mov eax, [rax + rcx * 4]
.ret:
    EPILOG
    ret

rng_float:                      ; -> XMM0 in [0, 1) (keeps XMM1)
    mov rax, [g_rng]
    mov rdx, rax
    shr rdx, 12
    xor rax, rdx
    mov rdx, rax
    shl rdx, 25
    xor rax, rdx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov [g_rng], rax
    mov rdx, 2685821657736338717
    imul rax, rdx
    shr rax, 40
    vcvtsi2ss xmm0, xmm0, eax
    vmulss xmm0, xmm0, [c_2m24]
    ret

; =============================================================================
;  Data
; =============================================================================
DATA
align 64
c_0f        times 32 db 0x0F
c_30        times 32 db 0x30
c_03        times 32 db 0x03
c_04        times 32 db 0x04
            times 16 db 32      ; (c_04 + 32: Q3_K's scale offset)
c_shuf4:                        ; broadcast 16-bit lane k
%assign k 0
%rep 8
    times 16 db 2 * k, 2 * k + 1
%assign k k + 1
%endrep
c_shuf6:                        ; low half: lane 2k, high half: lane 2k+1
%assign k 0
%rep 4
    times 8 db 4 * k, 4 * k + 1
    times 8 db 4 * k + 2, 4 * k + 3
%assign k k + 1
%endrep
c_perm      dd 0, 4, 1, 5, 2, 6, 3, 7
c_abs       times 8 dd 0x7FFFFFFF
c_sign      times 8 dd 0x80000000
c_exp_hi    times 8 dd 88.0
c_exp_lo    times 8 dd -87.0
c_log2e     times 8 dd 1.44269504088896341
c_ln2hi     times 8 dd 0.693359375
c_ln2lo     times 8 dd -2.12194440e-4
c_p0        times 8 dd 1.9875691500e-4
c_p1        times 8 dd 1.3981999507e-3
c_p2        times 8 dd 8.3334519073e-3
c_p3        times 8 dd 4.1665795894e-2
c_p4        times 8 dd 1.6666665459e-1
c_p5        times 8 dd 5.0000001201e-1
c_one8      times 8 dd 1.0
c_127i      times 8 dd 127
c_one       dd 1.0
c_127       dd 127.0
c_mbig      dd -1.0e30
c_2m24      dd 5.9604644775390625e-8
align 8
c_m1_64     dq -0.015625

gg_sizes    db 1, 1, 2, 2, 4, 4, 4, 1, 0, 0, 8, 8, 8

; byte classes for the pre-tokenizer
cls_tab:
%assign c 0
%rep 256
%if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c >= 128
    db C_LETTER
%elif c >= '0' && c <= '9'
    db C_DIGIT
%elif c = 9 || c = 11 || c = 12 || c = 32
    db C_SPACE
%elif c = 10 || c = 13
    db C_NL
%else
    db C_OTHER
%endif
%assign c c + 1
%endrep

k_arch      db 'general.architecture', 0
k_align     db 'general.alignment', 0
k_tokens    db 'tokenizer.ggml.tokens', 0
k_merges    db 'tokenizer.ggml.merges', 0
k_ttype     db 'tokenizer.ggml.token_type', 0
k_eos       db 'tokenizer.ggml.eos_token_id', 0
k_qwen3moe  db 'qwen3moe', 0
k_qwen3     db 'qwen3', 0
k_qwen2     db 'qwen2', 0
k_tokemb    db 'token_embd.weight', 0
k_outnorm   db 'output_norm.weight', 0
k_output    db 'output.weight', 0
k_imend     db '<|im_end|>'
k_eot       db '<|endoftext|>'

; model values: offset in g_hp, 0 = integer / 1 = float, name length, name
%macro HPKEY 3
%strlen %%len %3
    dw %1
    db %2, %%len
    db %3
%endmacro
HP_NLAYER   equ 0
HP_CTXTRAIN equ 4
HP_NEMBD    equ 8
HP_NFF      equ 12
HP_NHEAD    equ 16
HP_NHEADKV  equ 20
HP_KLEN     equ 24
HP_VLEN     equ 28
HP_EPS      equ 32
HP_ROPE     equ 36
HP_NEXP     equ 40
HP_NEXPUSED equ 44
HP_NFFEXP   equ 48
HP_SIZE     equ 52
hp_keys:
    HPKEY HP_NLAYER, 0, 'block_count'
    HPKEY HP_CTXTRAIN, 0, 'context_length'
    HPKEY HP_NEMBD, 0, 'embedding_length'
    HPKEY HP_NFF, 0, 'feed_forward_length'
    HPKEY HP_NHEAD, 0, 'attention.head_count'
    HPKEY HP_NHEADKV, 0, 'attention.head_count_kv'
    HPKEY HP_KLEN, 0, 'attention.key_length'
    HPKEY HP_VLEN, 0, 'attention.value_length'
    HPKEY HP_EPS, 1, 'attention.layer_norm_rms_epsilon'
    HPKEY HP_ROPE, 1, 'rope.freq_base'
    HPKEY HP_NEXP, 0, 'expert_count'
    HPKEY HP_NEXPUSED, 0, 'expert_used_count'
    HPKEY HP_NFFEXP, 0, 'expert_feed_forward_length'
    dd 0

; per-layer tensor names, in slot order
slot_names:
    db 'attn_norm.weight', 0
    db 'attn_q.weight', 0
    db 'attn_k.weight', 0
    db 'attn_v.weight', 0
    db 'attn_output.weight', 0
    db 'attn_q_norm.weight', 0
    db 'attn_k_norm.weight', 0
    db 'attn_q.bias', 0
    db 'attn_k.bias', 0
    db 'attn_v.bias', 0
    db 'ffn_norm.weight', 0
    db 'ffn_gate_inp.weight', 0
    db 'ffn_gate_exps.weight', 0
    db 'ffn_up_exps.weight', 0
    db 'ffn_down_exps.weight', 0
    db 'ffn_gate.weight', 0
    db 'ffn_up.weight', 0
    db 'ffn_down.weight', 0
    db 0

; llm_get: offsets from g_hp
lg_table:
    dw g_nvocab - g_hp, HP_NLAYER, g_nctx - g_hp, HP_NEMBD, g_eos - g_hp
    dw g_arch - g_hp, HP_NEXP, HP_NEXPUSED, HP_NHEAD, HP_NHEADKV
    dw HP_CTXTRAIN, g_nworkers - g_hp, g_gslots + 24 - g_hp

err_msgs:
    db 'unknown error', 0
    db 'not a GGUF file', 0
    db 'unsupported GGUF version', 0
    db 'unsupported model architecture (qwen3moe, qwen3 and qwen2 work)', 0
    db 'a tensor or value the model needs is missing', 0
    db 'unsupported tensor type (Q3_K, Q4_K, Q6_K and F32 work: use a Q4_K_M or Q3_K_S file)', 0
    db 'the file is damaged or incomplete', 0
    db 'unsupported attention head size (128 works)', 0
    db 'too many layers', 0
    db 'unexpected tensor shape', 0

; ---- variables -----------------------------------------------------------------
align 8
g_hp        times HP_SIZE db 0  ; model values (llm_get reads around here)
g_nvocab    dd 0
g_nctx      dd 0
g_eos       dd -1
g_arch      dd 0
g_nworkers  dd 0
align 8
g_model     dq 0
g_msize     dq 0
g_mend      dq 0
g_data      dq 0
g_ntensors  dq 0
g_align     dq 32
g_toks      dq 0
g_ntok      dq 0
g_merges    dq 0
g_nmerges   dq 0
g_ttype     dq 0
g_work      dq 0
g_wtotal    dq 0
g_vmask     dq 0
g_mmask     dq 0
g_kvlayer   dq 0
ev_nologits dq 0                ; (byte) 1: llm_eval skips the output layer
g_kvhalf    dq 0
g_hstride   dq 0
g_dbg       dq 0
g_rng       dq 1
g_tmpd      dq 0
ti_ne       times 3 dq 0
ti_off      dq 0
tk_out      dq 0
mv_f32      dq 0
att_k       dq 0
att_v       dq 0
; working-memory regions (offsets, then addresses after llm_setup)
g_p_first:
g_p_tokptr  dq 0
g_p_vhash   dq 0
g_p_mhash   dq 0
g_p_kv      dq 0
g_p_scores  dq 0
g_p_hist    dq 0
g_p_logits  dq 0
g_p_x       dq 0
g_p_xn      dq 0
g_p_tmp     dq 0
g_p_q       dq 0
g_p_att     dq 0
g_p_k       dq 0
g_p_v       dq 0
g_p_router  dq 0
g_p_g       dq 0
g_p_u       dq 0
g_p_y       dq 0
g_p_acta    dq 0
g_p_actb    dq 0
g_p_acth    dq 0
g_p_syms    dq 0
g_p_last:
g_mbits     dd 0
g_kvrow     dd 0
g_sstride   dd 0
g_nffuse    dd 0
g_nusel     dd 0
g_nthreads  dd 1
g_nspecial  dd 0
g_tmpi      dd 0
g_attscale  dd 0
g_eog       dd -1, -1, -1
ti_type     dd 0
tk_n        dd 0
tk_max      dd 0
mv_n        dd 0
att_n       dd 0
att_group   dd 1
ev_pos      dd 0
moe_max     dd 0
g_mwait     db 0
g_quit      db 0
align 4
g_utf       times 8 db 0
moe_e       times 8 dd 0
align 32
moe_w       times 8 dd 0
tk_val      times 64 dd 0
tk_id       times 64 dd 0
tk_p        times 64 dd 0
g_freq      times 64 dd 0
g_cos       times 64 dd 0
g_sin       times 64 dd 0
byte_tok    times 256 dd 0
cp2byte     times 324 dw 0
g_special   times MAX_SPECIAL dd 0
; job state, each counter on its own cache line
align 64
job_gen     dd 0
align 64
job_next    dd 0
align 64
job_done    dd 0
align 64
job_exited  dd 0
align 64
g_reg       dd 0
job_n       dd 0
job_func    dq 0
align 64
mv_tasks    times MAX_TASKS * TASK db 0
; tensor slots: token_embd, output_norm, output, then every layer
align 8
g_gslots    times 3 * SLOT db 0
g_layers    times MAX_LAYERS * LAYER_BYTES db 0
CODE
