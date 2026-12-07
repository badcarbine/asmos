; =============================================================================
;  qwen_ui.inc - qwen.bin's dashboard: a chat window and a panel, drawn in
;  the desktop's look (whatever AsmOS has: it is never changed by itself,
;  only by /theme), with a status bar on top and the keys at the bottom.
;
;    top bar   CPU temperature / clock / power, memory, tokens/s, context,
;              the panel tabs, which side has the keyboard, what it is doing
;    chat      the conversation (code in colour, tool calls, speed after
;              each answer) and the line being typed
;    panel     F1 HUD      CPU, compute use over time, memory, speed history,
;                          context, runtime
;              F2 Code     the code blocks of the answers; Enter saves one
;                          to \code on the stick
;              F3 System   processors, memory, firmware, screen, the model
;              F4 Hardware temperatures and the fans (qwen_hw.inc): a
;                          curve, full, fixed or the firmware's own
;
;  The model can use three tools (Qwen3-Coder's function calling):
;  list_themes, set_theme and system_status. Their description is a system
;  prompt that is read in the background as soon as the model is loaded.
;
;  The engine runs one token per pass of the main loop, so the keyboard and
;  the screen stay live while it thinks.
; =============================================================================

TR_MAX      equ 512 * 1024      ; characters of conversation kept
LN_MAX      equ 128 * 1024      ; lines
CB_MAX      equ 128             ; code blocks remembered
CAP_MAX     equ 4096            ; a tool call's text
TOOL_ROUNDS equ 4               ; tool calls per message, at most
HIST_N      equ 48              ; samples in the HUD graphs
TOP_H       equ 40
BOT_H       equ 26
UI_M        equ 10              ; margin and gap between windows
SAMPLE_MS   equ 1000

; colour numbers kept with each character (mapped to the look when drawn)
K_TEXT      equ 0
K_YOU       equ 1
K_QWEN      equ 2
K_CODE      equ 3
K_DIM       equ 4
K_TOOL      equ 5
K_ERR       equ 6
K_INPUT     equ 7

; what the engine is doing
ST_IDLE     equ 0               ; waiting for a message
ST_PREFILL  equ 1               ; reading tokens, then answering
ST_GEN      equ 2               ; answering
ST_CLOSE    equ 3               ; reading tokens, then waiting

; panels
P_HUD       equ 0
P_CODE      equ 1
P_SYS       equ 2
P_HW        equ 3

; UEFI scan codes
SCN_UP      equ 1
SCN_DOWN    equ 2
SCN_RIGHT   equ 3
SCN_LEFT    equ 4
SCN_HOME    equ 5
SCN_END     equ 6
SCN_PGUP    equ 9
SCN_PGDN    equ 10
SCN_F1      equ 11
SCN_F4      equ 14
SCN_ESC     equ 23

; ---- call an API with a literal string: UITXT x, y, 'text', colour ------------
%macro UITXT 4
    jmp %%skip
%%s db %3, 0
%%skip:
    push rdi
    push rsi
    push rdx
    push rcx
    push r8
    push r9
    mov edi, %1
    mov esi, %2
    lea rdx, [%%s]
    mov ecx, 200
    mov r8d, %4
    mov r9, -1
    api UI_TEXT
    pop r9
    pop r8
    pop rcx
    pop rdx
    pop rsi
    pop rdi
%endmacro

; the label of a panel meter: UITXT_P 'TEXT' at u_px, u_py
%macro UITXT_P 1
    jmp %%skip
%%s db %1, 0
%%skip:
    push rdx
    push rdi
    push rsi
    push rcx
    push r8
    lea rdx, [%%s]
    mov edi, [u_px]
    mov esi, [u_py]
    mov ecx, 8
    mov r8d, [u_col + 8]
    call text
    pop r8
    pop rcx
    pop rsi
    pop rdi
    pop rdx
%endmacro

; string builder: SB 'text' appends a literal
%macro SB 1
    jmp %%skip
%%s db %1, 0
%%skip:
    push rsi
    lea rsi, [%%s]
    call sb_s
    pop rsi
%endmacro

; =============================================================================
;  The loading window: the look is applied and shown before the model is
;  read, and the start-up messages (and the reading's progress) appear in a
;  window of that look instead of the terminal
; =============================================================================
BL_LINES    equ 16              ; messages kept
BL_W        equ 110             ; characters a line

boot_begin:
    push r15
    mov r15, [q_api]
    call sensors_init
    call ui_load_cfg            ; settings (the look is left as it is)
    call fan_init               ; and the fans, during the reading too
    mov byte [u_booted], 1
    mov byte [u_bootui], 1
    mov dword [u_bl_n], 1
    mov dword [u_bl_x], 0
    mov dword [u_load_pm], -1
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [u_bl_t], rax
    mov [u_bl_fan], rax
    COLOR C_TITLE
    PR {'Qwen3-Coder for AsmOS - a local coding assistant on the CPU', 10}
    COLOR C_INFO
    pop r15
    ret

; EDI = colour (the terminal's, or the loading window's kind of line)
set_color:
    cmp byte [u_bootui], 0
    je .term
    mov eax, K_TEXT             ; the line's colour, in the look's terms
    cmp edi, C_ERR
    jne .t1
    mov eax, K_ERR
.t1:
    cmp edi, C_TITLE
    jne .t2
    mov eax, K_QWEN
.t2:
    cmp edi, C_INFO
    jne .t3
    mov eax, K_DIM
.t3:
    mov [u_bl_k], al
    ret
.term:
    push r15
    mov r15, [q_api]
    api COLOR
    pop r15
    ret

; AL = character, into the loading window's lines (jumped to from out_c)
boot_putc:
    push rax
    push rcx
    push rdx
    push rdi
    cmp al, 10
    je .nl
    cmp al, 13
    je .cr
    mov ecx, [u_bl_x]
    cmp ecx, BL_W - 1
    jae .r
    mov edx, [u_bl_n]
    dec edx
    imul edx, edx, BL_W
    lea rdi, [u_bl]
    add rdi, rdx
    mov [rdi + rcx], al
    mov byte [rdi + rcx + 1], 0
    inc dword [u_bl_x]
    mov edx, [u_bl_n]           ; the line takes the colour in use
    lea rdi, [u_bl_kind]
    mov cl, [u_bl_k]
    mov [rdi + rdx - 1], cl
    jmp .r
.cr:
    mov dword [u_bl_x], 0
    jmp .r
.nl:
    mov dword [u_bl_x], 0
    mov eax, [u_bl_n]
    cmp eax, BL_LINES
    jb .more
    push rsi                    ; full: up a line
    lea rdi, [u_bl]
    lea rsi, [rdi + BL_W]
    mov ecx, (BL_LINES - 1) * BL_W
    rep movsb
    lea rdi, [u_bl_kind]
    lea rsi, [rdi + 1]
    mov ecx, BL_LINES - 1
    rep movsb
    pop rsi
    jmp .clr
.more:
    inc dword [u_bl_n]
.clr:
    mov edx, [u_bl_n]
    dec edx
    imul edx, edx, BL_W
    lea rdi, [u_bl]
    mov byte [rdi + rdx], 0
    call boot_draw
.r:
    pop rdi
    pop rdx
    pop rcx
    pop rax
    ret

; RAX = bytes read so far: the meter (redrawn at most 5 times a second, and
; once at the end); the fans once a second
boot_progress:
    push rbx
    push r12
    push r13
    mov r12, rax
    mov rax, r12                ; per mille
    imul rax, rax, 1000
    xor edx, edx
    div qword [q_total]
    mov [u_load_pm], eax
    mov [u_load_done], r12
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r13, rax
    sub rax, [u_bl_fan]         ; the fans
    cmp rax, [q_hz]
    jb .nf
    mov [u_bl_fan], r13
    push r15
    mov r15, [q_api]
    call sensors_read
    call fan_update
    pop r15
.nf:
    cmp r12, [q_total]
    jae .draw
    mov rax, r13
    sub rax, [u_bl_t]
    mov rcx, [q_hz]
    shr rcx, 2
    cmp rax, rcx
    jb .r
.draw:
    mov [u_bl_t], r13
    call boot_draw
.r:
    pop r13
    pop r12
    pop rbx
    ret

; The loading window, on the desktop of the look in use
boot_draw:
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r12
    push r15
    mov r15, [q_api]
    lea rdi, [u_col]
    api UI_COLORS
    api UI_DESKTOP
    api SCREEN_SIZE
    mov [u_sw], eax
    mov [u_sh], edx
    mov ecx, eax                ; a window: 900 wide at most, centred
    sub ecx, 80
    cmp ecx, 900
    jbe .w
    mov ecx, 900
.w:
    mov [u_bwin + 8], ecx
    sub eax, ecx
    shr eax, 1
    mov [u_bwin], eax
    mov eax, BL_LINES * 16 + 96
    mov [u_bwin + 12], eax
    mov ecx, [u_sh]
    sub ecx, eax
    shr ecx, 1
    mov [u_bwin + 4], ecx
    lea rax, [s_boot_title]
    mov [u_bwin + 16], rax
    mov dword [u_bwin + 24], 1
    lea rdi, [u_bwin]
    api UI_FRAME
    mov edi, [u_bwin + 28]      ; the inside
    mov esi, [u_bwin + 32]
    mov edx, [u_bwin + 36]
    mov ecx, [u_bwin + 40]
    mov r8d, [u_col + 20]
    call rect
    mov [u_px], edi
    add dword [u_px], 10
    mov [u_py], esi
    add dword [u_py], 8
    mov eax, edx
    sub eax, 20
    mov [u_pw], eax
    xor ebx, ebx                ; the messages
.l:
    cmp ebx, [u_bl_n]
    jae .meter
    lea rsi, [u_bl_kind]
    movzx eax, byte [rsi + rbx]
    call kcolor
    mov r8d, eax
    imul edx, ebx, BL_W
    lea rax, [u_bl]
    add rdx, rax
    mov edi, [u_px]
    mov esi, [u_py]
    mov ecx, [u_pw]
    shr ecx, 3
    call text
    add dword [u_py], 16
    inc ebx
    jmp .l
.meter:
    cmp dword [u_load_pm], 0
    jl .flush
    mov eax, [u_bwin + 32]      ; at the bottom of the window
    add eax, [u_bwin + 40]
    sub eax, 52
    mov [u_py], eax
    call sb_reset
    SB 'Reading the model  '
    mov eax, [u_load_pm]
    xor edx, edx
    mov ecx, 10
    div ecx
    call sb_dec
    SB ' %   '
    mov rax, [u_load_done]
    call sb_gb
    SB ' of '
    mov rax, [q_total]
    call sb_gb
    SB ' GB'
    rdtsc                       ; speed and time left
    shl rdx, 32
    or rax, rdx
    sub rax, [q_t0]
    xor edx, edx
    div qword [q_hz]            ; seconds so far
    test rax, rax
    jz .nospd
    mov r12, rax
    mov rax, [u_load_done]
    shr rax, 20
    xor edx, edx
    div r12                     ; MB/s
    test rax, rax
    jz .nospd
    push rax
    SB '   '
    call sb_dec
    SB ' MB/s'
    pop rcx
    cmp dword [u_load_pm], 1000
    jae .nospd
    mov rax, [q_total]          ; seconds left
    sub rax, [u_load_done]
    shr rax, 20
    xor edx, edx
    div rcx
    SB '   '
    call sb_mmss
    SB ' left'
.nospd:
    mov edi, [u_px]
    mov esi, [u_py]
    mov r8d, [u_col]
    call text_sb
    mov edi, [u_px]             ; the meter
    mov esi, [u_py]
    add esi, 20
    mov edx, [u_pw]
    mov ecx, 14
    mov eax, [u_load_pm]
    mov r8d, [u_col + 12]
    call meter
.flush:
    xor edi, edi
    xor esi, esi
    mov edx, [u_sw]
    mov ecx, [u_sh]
    api UI_FLUSH
    pop r15
    pop r12
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; RAX = bytes -> "8.2 GB" onto u_sb
sb_gb:
    shr rax, 20                 ; MB
    imul rax, rax, 10
    xor edx, edx
    mov ecx, 1024
    div rcx
    jmp sb_dec1

; EAX = seconds -> "m:ss" onto u_sb
sb_mmss:
    xor edx, edx
    mov ecx, 60
    div ecx
    push rdx
    call sb_dec
    mov al, ':'
    call sb_c
    pop rax
    cmp eax, 10
    jae .two
    push rax
    mov al, '0'
    call sb_c
    pop rax
.two:
    jmp sb_dec

; At the end of qwen.bin: the fans back to the firmware; an error shown in
; the loading window waits for a key
boot_exit:
    push r15
    mov r15, [q_api]
    call fan_auto
    cmp byte [u_bootui], 0
    je .r
    COLOR C_INFO
    PR {10, 'Press a key to go back to the terminal.', 10}
.k:
    api KEY_FULL
    test eax, eax
    jz .k
    mov byte [u_bootui], 0
.r:
    pop r15
    ret

; =============================================================================
;  Start and main loop
; =============================================================================
ui_main:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r15, [q_api]
    call ui_alloc
    jc .nomem
    mov byte [u_bootui], 0      ; the loading window is done
    cmp byte [u_booted], 0
    jne .bt
    call sensors_init
    call ui_load_cfg            ; settings (the look is left as it is)
    call fan_init               ; fan control, on laptops whose EC is known
.bt:
    call meminfo
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [u_start], rax
    mov [u_sample_t], rax
    mov byte [u_tools], 1
    mov dword [u_panel], P_HUD
    call conv_reset
    call ui_layout
    mov byte [u_full], 1
    call tr_welcome

.loop:
    cmp byte [u_quit], 0
    jne .exit
.keys:
    api KEY_FULL
    test eax, eax
    jz .work
    call ui_key
    jmp .keys
.work:
    call work_step
    call ui_periodic
    call ui_redraw
    jmp .loop
.exit:
    call fan_auto               ; the fans back to the firmware
    call ui_free
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.nomem:
    COLOR C_ERR
    PR {'Not enough memory for the dashboard.', 10}
    jmp .exit

; Forget the conversation: KV cache empty, the system prompt (tools) queued
conv_reset:
    mov dword [q_pos], 0
    mov dword [u_sysq], 0
    cmp byte [u_tools], 0       ; no system prompt: its cache entries get reused
    jne .t
    mov byte [u_sysok], 0
.t:
    mov dword [u_npend], 0
    mov dword [u_ipend], 0
    mov dword [u_turns], 0
    mov dword [u_state], ST_IDLE
    cmp byte [u_tools], 0
    je .r
    lea rsi, [s_sys_tools]
    call queue_text
    mov eax, [u_npend]          ; the system prompt ends at this position
    mov [u_sysq], eax
    call sys_restore            ; read before (this run, or saved on the stick)?
    jnc .done
    mov dword [u_state], ST_CLOSE
    mov byte [u_warm], 1
.r:
    ret
.done:
    mov dword [u_npend], 0
    mov dword [u_ipend], 0
    mov dword [u_sysq], 0
    mov byte [u_top_dirty], 1
    ret

; The system prompt is in the queue (u_npend tokens from position 0). Its
; KV cache entries never change once computed, so they are reused: still in
; memory after /reset, or loaded from \qwen.kv on the stick (written after
; the first warm-up). -> CF=0 and q_pos past the prompt if so.
sys_restore:
    push rsi
    push rdi
    push rcx
    mov ecx, [u_npend]
    test ecx, ecx
    jz .no
    cmp byte [u_sysok], 0
    je .file
    cmp ecx, [u_sysn]
    je .have
.file:
    mov byte [u_sysok], 0
    call kv_load
    jc .no
    mov ecx, [u_npend]
    mov [u_sysn], ecx
    mov byte [u_sysok], 1
.have:
    mov rsi, [q_toks]           ; the tokens, for the repetition penalty
    mov rdi, [g_p_hist]
    rep movsd
    mov eax, [u_sysn]
    mov [q_pos], eax
    pop rcx
    pop rdi
    pop rsi
    clc
    ret
.no:
    pop rcx
    pop rdi
    pop rsi
    stc
    ret

; -> RAX = a key for the model: file size and shape
kv_key:
    mov rax, [q_total]
    mov rdx, 0x100000001B3
    mov ecx, [g_kvrow]
    xor rax, rcx
    imul rax, rdx
    mov ecx, [g_hp + HP_NLAYER]
    xor rax, rcx
    imul rax, rdx
    mov ecx, [g_nvocab]
    xor rax, rcx
    imul rax, rdx
    mov ecx, [g_hp + HP_NEMBD]
    xor rax, rcx
    imul rax, rdx
    ret

; RBX = file, R8 = buffer, RDX = bytes: read exactly that much -> CF=1 if not
f_read:
    push rdx
    mov [q_tmp2], rdx
    mov rcx, rbx
    lea rdx, [q_tmp2]
    mov rax, [rcx + F_READ]
    call efi
    pop rdx
    test rax, rax
    jnz .bad
    cmp [q_tmp2], rdx
    jne .bad
    clc
    ret
.bad:
    stc
    ret

; RBX = file, R8 = buffer, RDX = bytes -> CF=1 if not all written
f_write:
    push rdx
    mov [q_tmp2], rdx
    mov rcx, rbx
    lea rdx, [q_tmp2]
    mov rax, [rcx + F_WRITE]
    call efi
    pop rdx
    test rax, rax
    jnz .bad
    cmp [q_tmp2], rdx
    jne .bad
    clc
    ret
.bad:
    stc
    ret

; \qwen.kv: 'QKV1', tokens (dd), model key (dq), the token ids, then for
; each layer the K and V rows of those positions.
; Load it if it matches the queued system prompt -> CF=0
kv_load:
    push rbx
    push r12
    push r13
    lea r8, [w_kvfile]
    mov qword [q_tmp2], 1       ; read
    call cfg_open
    jc .ret
    mov rbx, [q_tmp]
    lea r8, [u_kvhdr]
    mov edx, 16
    call f_read
    jc .close
    cmp dword [u_kvhdr], 'QKV1'
    jne .bad
    mov eax, [u_kvhdr + 4]
    cmp eax, [u_npend]
    jne .bad
    call kv_key
    cmp rax, [u_kvhdr + 8]
    jne .bad
    mov r12d, [u_npend]         ; the token ids, after the queue, compared
    mov r8, [q_toks]
    lea r8, [r8 + r12 * 4]
    lea edx, [r12d * 4]
    call f_read
    jc .close
    mov rsi, [q_toks]
    lea rdi, [rsi + r12 * 4]
    mov ecx, r12d
    repe cmpsd
    jne .bad
    imul r12d, [g_kvrow]        ; R12 = bytes per layer half
    xor r13d, r13d
.l:
    cmp r13d, [g_hp + HP_NLAYER]
    jae .ok
    mov r8, [g_kvlayer]
    imul r8, r13
    add r8, [g_p_kv]
    mov rdx, r12
    call f_read
    jc .close
    mov r8, [g_kvlayer]
    imul r8, r13
    add r8, [g_p_kv]
    add r8, [g_kvhalf]
    mov rdx, r12
    call f_read
    jc .close
    inc r13d
    jmp .l
.ok:
    mov rcx, rbx
    mov rax, [rcx + F_CLOSE]
    call efi
    clc
    jmp .ret
.bad:
    stc
.close:
    pushf
    mov rcx, rbx
    mov rax, [rcx + F_CLOSE]
    call efi
    popf
    stc
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; Write \qwen.kv for the system prompt (u_sysn positions)
kv_save:
    push rbx
    push r12
    push r13
    lea rsi, [s_kv_saving]
    call notify.hdr
    call ui_redraw
    lea r8, [w_kvfile]          ; an old one: delete it first
    mov qword [q_tmp2], 3
    call cfg_open
    jc .create
    mov rcx, [q_tmp]
    mov rax, [rcx + 24]
    call efi
.create:
    lea r8, [w_kvfile]
    mov rax, 0x8000000000000003
    mov [q_tmp2], rax
    call cfg_open
    jc .fail
    mov rbx, [q_tmp]
    mov dword [u_kvhdr], 'QKV1'
    mov eax, [u_sysn]
    mov [u_kvhdr + 4], eax
    call kv_key
    mov [u_kvhdr + 8], rax
    lea r8, [u_kvhdr]
    mov edx, 16
    call f_write
    jc .bad
    mov r12d, [u_sysn]
    mov r8, [g_p_hist]
    lea edx, [r12d * 4]
    call f_write
    jc .bad
    imul r12d, [g_kvrow]
    xor r13d, r13d
.l:
    cmp r13d, [g_hp + HP_NLAYER]
    jae .done
    mov r8, [g_kvlayer]
    imul r8, r13
    add r8, [g_p_kv]
    mov rdx, r12
    call f_write
    jc .bad
    mov r8, [g_kvlayer]
    imul r8, r13
    add r8, [g_p_kv]
    add r8, [g_kvhalf]
    mov rdx, r12
    call f_write
    jc .bad
    inc r13d
    jmp .l
.done:
    mov rcx, rbx
    mov rax, [rcx + F_FLUSH]
    call efi
    mov rcx, rbx
    mov rax, [rcx + F_CLOSE]
    call efi
    lea rsi, [s_kv_saved]
    call notify.hdr
    jmp .ret
.bad:                           ; half written: don't leave it
    mov rcx, rbx
    mov rax, [rcx + 24]
    call efi
.fail:
    lea rsi, [s_kv_fail]
    call notify.hdr
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; RSI = zero-terminated text: tokenize it onto the end of the queue
; -> CF=1 if it doesn't fit in the context
queue_text:
    push rsi
    push rdi
    mov rdi, rsi
    xor ecx, ecx
.len:
    cmp byte [rdi + rcx], 0
    je .l
    inc ecx
    jmp .len
.l:
    mov rdx, rcx
    mov rcx, rsi
    mov eax, [u_npend]
    mov r8, [q_toks]
    lea r8, [r8 + rax * 4]
    mov r9d, [q_ctx]            ; room left: context - position - queued
    sub r9d, [q_pos]
    sub r9d, [u_npend]
    add r9d, [u_ipend]
    sub r9d, 8
    jle .full
    push r9
    LLM llm_tokenize
    pop r9
    cmp eax, r9d
    jae .full                   ; (cut short)
    add [u_npend], eax
    pop rdi
    pop rsi
    clc
    ret
.full:
    pop rdi
    pop rsi
    stc
    ret

; ECX = token: onto the end of the queue
queue_tok:
    mov eax, [u_npend]
    mov rdx, [q_toks]
    mov [rdx + rax * 4], ecx
    inc dword [u_npend]
    ret

; ---- one unit of work: a queued token, or one generated token -------------------
work_step:
    mov eax, [u_ipend]
    cmp eax, [u_npend]
    jb .feed
    cmp dword [u_state], ST_GEN
    je gen_step
    cmp byte [u_kvsave], 0      ; the warm-up is done: keep it for next time
    je .stall
    cmp dword [u_state], ST_IDLE
    jne .stall
    mov byte [u_kvsave], 0
    jmp kv_save
.stall:
    mov ecx, 5000               ; nothing to do: 5 ms
    mov rax, [q_bs]
    mov rax, [rax + BS_STALL]
    call efi
    ret
.feed:
    mov rdx, [q_toks]
    mov ecx, [rdx + rax * 4]
    inc eax                     ; only the last queued token needs logits
    cmp eax, [u_npend]
    setb byte [ev_nologits]
    call eval_tok
    mov byte [ev_nologits], 0
    jc .full
    inc dword [u_ipend]
    mov eax, [u_sysq]           ; the end of the system prompt?
    test eax, eax
    jz .ns
    cmp eax, [q_pos]
    jne .ns
    mov [u_sysn], eax
    mov byte [u_sysok], 1
    mov dword [u_sysq], 0
    mov byte [u_kvsave], 1
.ns:
    mov eax, [u_ipend]
    cmp eax, [u_npend]
    jb .r
    mov dword [u_ipend], 0      ; queue done
    mov dword [u_npend], 0
    cmp dword [u_state], ST_PREFILL
    je .answer
    mov dword [u_state], ST_IDLE
    mov byte [u_warm], 0
    mov byte [u_top_dirty], 1
.r:
    ret
.answer:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [q_t1], rax
    mov dword [u_gen], 0
    mov dword [u_state], ST_GEN
    mov byte [u_top_dirty], 1
    cmp byte [u_stop], 0        ; Esc while reading the message
    jne end_turn
    ret
.full:
    mov dword [u_ipend], 0
    mov dword [u_npend], 0
    mov dword [u_state], ST_IDLE
    lea rsi, [s_ctx_full]
    mov ah, K_ERR
    call tr_line
    ret

; ECX = token at q_pos -> logits kept, q_pos + 1; CF=1 if the context is full
eval_tok:
    push rbx
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rbx, rax
    mov edx, [q_pos]
    LLM llm_eval
    test rax, rax
    jz .full
    mov [q_logits], rax
    inc dword [q_pos]
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, rbx
    add [u_busy], rax
    pop rbx
    clc
    ret
.full:
    pop rbx
    stc
    ret

; Sample a token, show it (or collect it, inside a tool call), feed it back
gen_step:
    push rbx
    cmp byte [u_stop], 0
    jne .stop
    mov eax, [q_pos]
    add eax, 4
    cmp eax, [q_ctx]
    jae .ctxfull
    mov rcx, [q_logits]
    mov edx, [q_pos]
    lea r8, [q_sp]
    LLM llm_sample
    mov ebx, eax
    cmp ebx, [u_tc_open]        ; <tool_call>: collect until </tool_call>
    jne .n1
    cmp byte [u_tools], 0
    je .n1
    mov byte [u_cap], 1
    mov dword [u_caplen], 0
    jmp .feed
.n1:
    cmp ebx, [u_tc_close]
    jne .n2
    cmp byte [u_cap], 0
    jne tool_call               ; (pops RBX itself)
.n2:
    mov ecx, ebx
    LLM llm_is_eog
    test eax, eax
    jnz .end
    mov ecx, ebx
    mov rdx, [q_scr]
    add rdx, TXT_TOK
    LLM llm_token_str
    mov rsi, [q_scr]
    add rsi, TXT_TOK
    mov ecx, eax
    cmp byte [u_cap], 0
    jne .cap
.show:
    test ecx, ecx
    jz .feed
    lodsb
    call ans_byte
    dec ecx
    jmp .show
.cap:
    test ecx, ecx
    jz .feed
    mov edx, [u_caplen]
    cmp edx, CAP_MAX - 1
    jae .feed
    lodsb
    lea rdi, [u_capbuf]
    mov [rdi + rdx], al
    inc dword [u_caplen]
    dec ecx
    jmp .cap
.feed:
    mov ecx, ebx
    call eval_tok
    jc .ctxfull
    inc dword [u_gen]
    pop rbx
    ret
.stop:
    mov byte [u_stopped], 1
    jmp .end
.ctxfull:
    mov byte [u_stopped], 2
.end:
    pop rbx
    jmp end_turn

; The answer is over: speed line, then <|im_end|>\n into the model
end_turn:
    push rbx
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [q_t2], rax
    mov byte [u_cap], 0
    call tr_nl0
    cmp byte [u_stopped], 1
    jne .s1
    lea rsi, [s_stopped]
    mov ah, K_DIM
    call tr_str
.s1:
    cmp byte [u_stopped], 2
    jne .s2
    lea rsi, [s_ctx_full]
    mov ah, K_ERR
    call tr_line
.s2:
    call sb_reset               ; [48 tok | 12.4 tok/s | ctx=3027/32768]
    SB '['
    mov eax, [u_gen]
    call sb_dec
    SB ' tok | '
    mov eax, [u_gen]
    mov rcx, [q_t2]
    sub rcx, [q_t1]
    call rate10
    mov [u_last_rate], eax
    call sb_dec1
    SB ' tok/s | ctx='
    mov eax, [q_pos]
    call sb_dec
    SB '/'
    mov eax, [q_ctx]
    call sb_dec
    SB ']'
    lea rsi, [u_sb]
    mov ah, K_DIM
    call tr_line
    mov eax, [u_last_rate]      ; speed history and peak
    cmp dword [u_gen], 4
    jb .nohist
    call hist_rate
    cmp eax, [u_peak]
    jbe .nohist
    mov [u_peak], eax
.nohist:
    inc dword [u_turns]
    mov byte [u_stop], 0
    mov byte [u_stopped], 0
    mov dword [u_npend], 0
    mov dword [u_ipend], 0
    mov ecx, [u_tc_close]       ; a tool call cut short still gets closed
    mov eax, [q_pos]
    add eax, 2
    cmp eax, [q_ctx]
    ja .idle
    mov ecx, [q_imend]
    call queue_tok
    mov ecx, [q_nltok]
    call queue_tok
    mov dword [u_state], ST_CLOSE
    mov byte [u_top_dirty], 1
    pop rbx
    ret
.idle:
    mov dword [u_state], ST_IDLE
    mov byte [u_top_dirty], 1
    pop rbx
    ret

; ---- the user pressed Enter ---------------------------------------------------
send_input:
    push rbx
    mov ecx, [u_inlen]
    test ecx, ecx
    jz .r
    mov rsi, [q_scr]            ; the typed line, zero-terminated
    mov byte [rsi + rcx], 0
    cmp byte [rsi], '/'
    jne .msg
    call command
    jmp .clear
.msg:
    cmp dword [u_state], ST_IDLE
    je .go
    cmp byte [u_warm], 0        ; still reading the system prompt: queue it
    je .busy
    cmp dword [u_state], ST_CLOSE
    jne .busy
.go:
    call tr_nl0                 ; show it
    lea rsi, [s_you]
    mov ah, K_YOU
    call tr_str
    mov rsi, [q_scr]
    mov ah, K_TEXT
    call tr_line
    mov rdi, [q_scr]            ; template it
    add rdi, TXT_PROMPT
    mov rbx, rdi
    lea rsi, [s_user]
    call strcpy
    mov rsi, [q_scr]
    mov ecx, [u_inlen]
    rep movsb
    lea rsi, [s_asst]
    call strcpy
    mov byte [rdi], 0
    mov rsi, rbx
    call queue_text
    jc .toolong
    mov byte [u_toolrounds], 0
    mov byte [u_warm], 0
    lea rsi, [s_qwen]
    mov ah, K_QWEN
    call tr_str
    call ans_reset
    mov dword [u_state], ST_PREFILL
    mov dword [u_scroll], 0
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [q_t0], rax
    mov eax, [u_npend]
    sub eax, [u_ipend]
    mov [u_promptn], eax
    jmp .clear
.toolong:
    lea rsi, [s_ctx_full]
    mov ah, K_ERR
    call tr_line
    jmp .clear
.busy:
    lea rsi, [s_busy]
    mov ah, K_ERR
    call tr_line
    jmp .r                      ; keep the line
.clear:
    mov dword [u_inlen], 0
    mov byte [u_chat_dirty], 1
.r:
    pop rbx
    ret

; RSI = the typed command
command:
    push rbx
    mov rbx, rsi
    lea rdi, [c_exit]
    call prefix
    je .quit
    lea rdi, [c_quit]
    call prefix
    je .quit
    lea rdi, [c_reset]
    call prefix
    je .reset
    lea rdi, [c_clear]
    call prefix
    je .clear
    lea rdi, [c_tools]
    call prefix
    je .tools
    lea rdi, [c_theme]
    call prefix
    je .theme
    lea rdi, [c_save]
    call prefix
    je .save
    lea rdi, [c_fan]
    call prefix
    je .fan
    lea rdi, [c_effort]
    call prefix
    je .effort
.help:
    lea rsi, [s_help]
    mov ah, K_DIM
    call tr_line
    jmp .r
.quit:
    mov byte [u_quit], 1
    jmp .r
.reset:
    call busy_check
    jc .r
    call tr_clear
    call cb_clear
    call conv_reset
    lea rsi, [s_reset_done]
    mov ah, K_DIM
    call tr_line
    jmp .r
.clear:
    call tr_clear
    jmp .r
.tools:
    call busy_check
    jc .r
    cmp byte [rsi], ' '
    jne .tshow
    inc rsi
    lea rdi, [w_on]
    call prefix
    mov al, 1
    je .tset
    lea rdi, [w_off]
    call prefix
    jne .tshow
    xor al, al
.tset:
    mov [u_tools], al
    call conv_reset
    lea rsi, [s_tools_reset]
    mov ah, K_DIM
    call tr_line
.tshow:
    lea rsi, [s_tools_on]
    cmp byte [u_tools], 0
    jne .ts
    lea rsi, [s_tools_off]
.ts:
    mov ah, K_DIM
    call tr_line
    mov byte [u_top_dirty], 1
    jmp .r
.theme:
    cmp byte [rsi], ' '
    jne .tlist
    inc rsi
    call theme_by_name          ; -> RSI = result text
    mov ah, K_TOOL
    call tr_line
    jmp .r
.tlist:
    call themes_text            ; -> u_toolres
    lea rsi, [u_toolres]
    mov ah, K_TOOL
    call tr_line
    jmp .r
.fan:
    cmp byte [rsi], ' '
    jne .fanshow
    inc rsi
    call fan_command
    jmp .fanout
.fanshow:
    lea rsi, [s_fan_none]
    cmp byte [u_fan_ok], 0
    je .fanout
    call fan_state_text
.fanout:
    mov ah, K_TOOL
    call tr_line
    jmp .r
.save:
    call save_chat
    jmp .r
.effort:
    lea rsi, [s_effort]
    mov ah, K_DIM
    call tr_line
.r:
    pop rbx
    ret

busy_check:                     ; CF=1 (and a message) while answering
    cmp dword [u_state], ST_PREFILL
    je .busy
    cmp dword [u_state], ST_GEN
    je .busy
    clc
    ret
.busy:
    push rsi
    lea rsi, [s_busy]
    mov ah, K_ERR
    call tr_line
    pop rsi
    stc
    ret

; ---- a tool call: run it, give the model the answer, let it go on ---------------
; (entered from gen_step with RBX = the </tool_call> token on the stack)
tool_call:
    mov ecx, ebx                ; </tool_call> is part of the answer
    call eval_tok
    pop rbx
    mov byte [u_cap], 0
    mov eax, [u_caplen]
    lea rdi, [u_capbuf]
    mov byte [rdi + rax], 0
    call tr_nl0
    call run_tool               ; -> u_toolres, and a [TOOL] line shown
    mov ecx, [q_imend]          ; <|im_end|>\n<|im_start|>user\n<tool_response>...
    call queue_tok
    mov ecx, [q_nltok]
    call queue_tok
    mov rdi, [q_scr]
    add rdi, TXT_PROMPT
    push rdi
    lea rsi, [s_tr_open]
    call strcpy
    lea rsi, [u_toolres]
    call strcpy
    lea rsi, [s_tr_close]
    call strcpy
    mov byte [rdi], 0
    pop rsi
    call queue_text
    jc .full
    inc byte [u_toolrounds]
    cmp byte [u_toolrounds], TOOL_ROUNDS
    ja .full
    lea rsi, [s_qwen]
    mov ah, K_QWEN
    call tr_str
    call ans_reset
    mov dword [u_state], ST_PREFILL
    mov byte [u_top_dirty], 1
    ret
.full:
    mov dword [u_npend], 0
    mov dword [u_ipend], 0
    jmp end_turn

; u_capbuf = "<function=NAME>\n<parameter=P>\nVALUE\n</parameter>\n</function>"
run_tool:
    push rbx
    push r12
    lea rsi, [u_capbuf]
    lea rdi, [s_fn_tag]
    call find_str               ; -> RSI after "<function=", or CF
    jc .bad
    lea rdi, [u_toolname]       ; the name, up to '>'
    xor ecx, ecx
.n:
    mov al, [rsi]
    cmp al, '>'
    je .nd
    test al, al
    jz .nd
    cmp ecx, 30
    jae .ns
    mov [rdi + rcx], al
    inc ecx
.ns:
    inc rsi
    jmp .n
.nd:
    mov byte [rdi + rcx], 0
    mov byte [u_toolarg], 0     ; first parameter's value, trimmed
    lea rdi, [s_par_tag]
    call find_str
    jc .call
.pn:
    mov al, [rsi]               ; past "NAME>"
    test al, al
    jz .call
    inc rsi
    cmp al, '>'
    jne .pn
.ws:
    cmp byte [rsi], 10
    je .wsn
    cmp byte [rsi], ' '
    jne .val
.wsn:
    inc rsi
    jmp .ws
.val:
    lea rdi, [u_toolarg]
    xor ecx, ecx
.v:
    mov al, [rsi + rcx]
    test al, al
    jz .vd
    cmp al, '<'
    je .vd
    cmp ecx, 120
    jae .vd
    mov [rdi + rcx], al
    inc ecx
    jmp .v
.vd:
    test ecx, ecx               ; trim the end
    jz .vz
    cmp byte [rdi + rcx - 1], 10
    je .vt
    cmp byte [rdi + rcx - 1], ' '
    jne .vz
.vt:
    dec ecx
    jmp .vd
.vz:
    mov byte [rdi + rcx], 0
.call:
    lea rsi, [u_toolname]
    lea rdi, [t_set_theme]
    call str_eq
    je .set
    lea rdi, [t_list_themes]
    call str_eq
    je .list
    lea rdi, [t_status]
    call str_eq
    je .status
.bad:
    lea rsi, [s_tool_unknown]
    lea rdi, [u_toolres]
    call strcpy
    mov byte [rdi], 0
    mov r12d, K_ERR
    jmp .show
.set:
    lea rsi, [u_toolarg]
    call theme_by_name          ; -> RSI = result
    lea rdi, [u_toolres]
    call strcpy
    mov byte [rdi], 0
    mov r12d, K_TOOL
    jmp .show
.list:
    call themes_text
    mov r12d, K_TOOL
    jmp .show
.status:
    call status_text
    mov r12d, K_TOOL
.show:                          ; [TOOL] name(arg) -> first line of result
    call sb_reset
    SB '[TOOL] '
    lea rsi, [u_toolname]
    call sb_s
    SB '('
    lea rsi, [u_toolarg]
    call sb_s
    SB ') -> '
    lea rsi, [u_toolres]
    mov ecx, 60
.f:
    lodsb
    test al, al
    jz .fd
    cmp al, 10
    je .fd
    call sb_c
    dec ecx
    jnz .f
.fd:
    lea rsi, [u_sb]
    mov eax, r12d
    mov ah, al
    call tr_line
    pop r12
    pop rbx
    ret

; RSI = text, RDI = what to find -> RSI just after it, or CF=1
find_str:
    push rbx
.s:
    cmp byte [rsi], 0
    je .no
    xor ecx, ecx
.c:
    mov al, [rdi + rcx]
    test al, al
    jz .yes
    cmp al, [rsi + rcx]
    jne .next
    inc ecx
    jmp .c
.next:
    inc rsi
    jmp .s
.yes:
    add rsi, rcx
    pop rbx
    clc
    ret
.no:
    pop rbx
    stc
    ret

; RSI, RDI = zero-terminated -> ZF=1 if equal (ignoring case)
str_eq:
    push rsi
    push rdi
    push rax
.l:
    mov al, [rsi]
    mov ah, [rdi]
    or al, 0x20
    or ah, 0x20
    cmp al, ah
    jne .r
    cmp byte [rsi], 0
    je .r
    inc rsi
    inc rdi
    jmp .l
.r:
    pop rax
    pop rdi
    pop rsi
    ret

; =============================================================================
;  Themes
; =============================================================================
; Fill u_themes (the scheme files on the stick)
themes_scan:
    api THEME_LIST
    mov [u_th_list], rax
    mov [u_th_n], edx
    ret

; RSI = name ("default", a file name, or part of one) -> apply it;
; RSI = result text
theme_by_name:
    push rbx
    push r12
    mov r12, rsi
    lea rdi, [w_dflt]
    call str_eq
    je .builtin
    lea rdi, [w_asmos]
    call str_eq
    je .builtin
    call themes_scan
    xor ebx, ebx
.l:
    cmp ebx, [u_th_n]
    jae .none
    call th_name                ; RBX -> RSI = file name without extension
    mov rdi, r12
    call contains_ci            ; either way round
    je .hit
    xchg rsi, rdi
    call contains_ci
    je .hit
    inc ebx
    jmp .l
.hit:
    mov eax, ebx
    xor ecx, ecx
    call theme_apply
    jmp .r
.builtin:
    mov eax, -1
    xor ecx, ecx
    call theme_apply
    jmp .r
.none:
    call sb_reset
    SB 'No theme called "'
    mov rsi, r12
    call sb_s
    SB '". '
    call themes_text            ; appends the list to u_toolres
    lea rsi, [u_toolres]
    call sb_s
    lea rsi, [u_sb]
.r:
    pop r12
    pop rbx
    ret

; EAX = theme number (-1 = AsmOS's look), ECX = scheme in the file
; -> applied (for this run); RSI = result text
theme_apply:
    push rbx
    push r12
    mov ebx, eax
    mov r12d, ecx
    xor edi, edi
    cmp ebx, -1
    je .go
    imul rdi, rbx, 320
    add rdi, [u_th_list]
.go:
    mov esi, r12d
    api THEME_APPLY
    test rax, rax
    jnz .err
    mov [u_th_cur], ebx
    mov [u_th_sub], r12d
    call sb_reset
    SB 'OK, now using '
    cmp ebx, -1
    jne .named
    SB "AsmOS's own look (default)"
    jmp .done
.named:
    mov rsi, rdx                ; "Scheme: name (1 of 3)"
    call sb_s
.done:
    call ui_layout
    mov byte [u_full], 1
    lea rsi, [u_sb]
    pop r12
    pop rbx
    clc
    ret
.err:
    mov rsi, rax
    pop r12
    pop rbx
    stc
    ret

; EBX = theme number -> RSI = its file name, no extension (in u_thname)
th_name:
    push rdi
    push rcx
    imul rsi, rbx, 320
    add rsi, [u_th_list]
    mov eax, [rsi + 264]
    add rsi, rax
    lea rdi, [u_thname]
    xor ecx, ecx
.c:
    mov al, [rsi + rcx]
    test al, al
    jz .e
    cmp al, '.'
    je .e
    cmp ecx, 60
    jae .e
    mov [rdi + rcx], al
    inc ecx
    jmp .c
.e:
    mov byte [rdi + rcx], 0
    lea rsi, [u_thname]
    pop rcx
    pop rdi
    ret

; RSI = text, RDI = word -> ZF=1 if the text contains the word (ignoring
; case; an empty word never matches)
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
    xor eax, eax                ; ZF=1
    jmp .r
.no:
    or eax, 1                   ; ZF=0
.r:
    pop rcx
    pop rax
    pop rsi
    ret

; -> u_toolres = "Themes: default (AsmOS), titanium, xeroxstar, ... In use: x"
themes_text:
    push rbx
    push rdi
    call themes_scan
    lea rdi, [u_toolres]
    lea rsi, [s_th_list]
    call strcpy
    xor ebx, ebx
.l:
    cmp ebx, [u_th_n]
    jae .e
    lea rax, [u_toolres + 900]
    cmp rdi, rax
    jae .e
    mov ax, ', '
    stosw
    call th_name
    call strcpy
    inc ebx
    jmp .l
.e:
    lea rsi, [s_th_inuse]
    call strcpy
    cmp dword [u_th_cur], -2
    jne .n1
    lea rsi, [s_th_asis]
    call strcpy
    jmp .z
.n1:
    cmp dword [u_th_cur], -1
    jne .n
    lea rsi, [w_dflt]
    call strcpy
    jmp .z
.n:
    mov ebx, [u_th_cur]
    cmp ebx, [u_th_n]
    jae .z
    call th_name
    call strcpy
.z:
    mov byte [rdi], 0
    pop rdi
    pop rbx
    ret

; -> u_toolres = the machine's state, for system_status
status_text:
    call sensors_read
    call sb_reset
    SB 'CPU: '
    lea rsi, [u_brand]
    call sb_s
    SB ', '
    mov eax, [q_nworkers]
    inc eax
    call sb_dec
    SB ' cores in use'
    cmp dword [u_temp], 0
    je .nt
    SB ', '
    mov eax, [u_temp]
    call sb_dec
    SB ' C'
.nt:
    cmp dword [u_mhz], 0
    je .nf
    SB ', '
    mov eax, [u_mhz]
    call sb_dec
    SB ' MHz'
.nf:
    cmp dword [u_watts10], 0
    je .nw
    SB ', '
    mov eax, [u_watts10]
    call sb_dec1
    SB ' W'
.nw:
    SB '. Memory: '
    mov rax, [u_ram]
    call sb_size
    SB ' total, model '
    mov rax, [q_total]
    call sb_size
    SB ', KV cache and work '
    mov rax, [q_worksz]
    call sb_size
    SB '. Speed: last answer '
    mov eax, [u_last_rate]
    call sb_dec1
    SB ' tokens/s, peak '
    mov eax, [u_peak]
    call sb_dec1
    SB '. Context: '
    mov eax, [q_pos]
    call sb_dec
    SB ' of '
    mov eax, [q_ctx]
    call sb_dec
    SB ' tokens. OS: AsmOS (x86-64 assembly, ring 0, UEFI).'
    lea rsi, [u_sb]
    lea rdi, [u_toolres]
    call strcpy
    mov byte [rdi], 0
    ret

; ---- \qwen.cfg: "fan=..." -------------------------------------------------------
; The look is never changed here: qwen keeps whatever look AsmOS has (the
; terminal's "theme" command, or the built-in one). Only /theme changes it.
ui_load_cfg:
    push rbx
    mov dword [u_th_cur], -2    ; AsmOS's current look, untouched
    call themes_scan
    lea r8, [w_cfg]
    mov qword [q_tmp2], 1       ; read
    call cfg_open
    jc .r
    mov rbx, [q_tmp]
    mov qword [q_tmp2], 1000
    mov rcx, rbx
    lea rdx, [q_tmp2]
    lea r8, [u_cfg]
    mov rax, [rcx + F_READ]
    call efi
    mov rcx, rbx
    mov rax, [rcx + F_CLOSE]
    call efi
    mov rax, [q_tmp2]
    lea rdi, [u_cfg]
    mov byte [rdi + rax], 0
    call cfg_fan                ; fan=curve | max | auto | NN
.r:
    pop rbx
    ret

; u_cfg holds \qwen.cfg: its fan= line -> u_fan_mode (and u_fan_fixed)
cfg_fan:
    lea rsi, [u_cfg]
    lea rdi, [w_fan_eq]
    call find_str
    jc .r
    movzx eax, byte [rsi]
    sub eax, '0'
    cmp eax, 9
    jbe .num
    lea rdi, [fc1]
    call prefix
    mov eax, FM_MAX
    je .set
    lea rdi, [fc3]
    call prefix
    mov eax, FM_FIRM
    je .set
    mov eax, FM_CURVE
.set:
    mov [u_fan_mode], eax
    mov [u_hwsel], eax
.r:
    ret
.num:
    call get_num
    call fan_clamp
    mov [u_fan_fixed], eax
    mov eax, FM_FIXED
    jmp .set

ui_save_cfg:
    push rbx
    push rdi
    push rsi
    lea rdi, [u_cfg]
    lea rsi, [w_fan_eq]         ; fan=curve / max / auto / the fixed %
    call strcpy
    mov eax, [u_fan_mode]
    cmp eax, FM_FIXED
    jne .fname
    mov eax, [u_fan_fixed]
    call str_dec
    jmp .fnl
.fname:
    lea rsi, [fm_cfg_names]
    mov eax, [rsi + rax * 4]
    add rsi, rax
    call strcpy
.fnl:
    mov al, 10
    stosb
    mov rcx, rdi
    lea rsi, [u_cfg]
    sub rcx, rsi
    lea rdi, [w_cfg]
    call write_file
    pop rsi
    pop rdi
    pop rbx
    ret

; EAX -> decimal at RDI (RDI past it)
str_dec:
    push rbx
    push rcx
    push rdx
    mov ebx, 10
    xor ecx, ecx
.d:
    xor edx, edx
    div ebx
    push rdx
    inc ecx
    test eax, eax
    jnz .d
.o:
    pop rax
    add al, '0'
    stosb
    loop .o
    pop rdx
    pop rcx
    pop rbx
    ret

; R8 = UTF-16 path, [q_tmp2] = open mode -> [q_tmp] = file, CF=1 if not
cfg_open:
    cmp qword [q_root], 0
    je .no
    mov rcx, [q_root]
    lea rdx, [q_tmp]
    mov r9, [q_tmp2]
    xor r10d, r10d
    mov rax, [rcx + F_OPEN]
    call efi
    test rax, rax
    jnz .no
    clc
    ret
.no:
    stc
    ret

; RDI = UTF-16 path, RSI = data, RCX = bytes: write the file (replacing it)
; -> CF=1 if it couldn't be written
write_file:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rcx
    mov r8, r12                 ; an old one: delete it first
    mov qword [q_tmp2], 3
    call cfg_open
    jc .create
    mov rcx, [q_tmp]
    mov rax, [rcx + 24]         ; Delete (closes it too)
    call efi
.create:
    mov r8, r12
    mov rax, 0x8000000000000003 ; create | read | write
    mov [q_tmp2], rax
    call cfg_open
    jc .fail
    mov rbx, [q_tmp]
    mov [q_tmp2], r14
    mov rcx, rbx
    lea rdx, [q_tmp2]
    mov r8, r13
    mov rax, [rcx + F_WRITE]
    call efi
    push rax
    mov rcx, rbx
    mov rax, [rcx + F_FLUSH]
    call efi
    mov rcx, rbx
    mov rax, [rcx + F_CLOSE]
    call efi
    pop rax
    test rax, rax
    jnz .fail
    pop r14
    pop r13
    pop r12
    pop rbx
    clc
    ret
.fail:
    pop r14
    pop r13
    pop r12
    pop rbx
    stc
    ret

; The \code folder (made if missing) -> CF=1 if it can't be
make_code_dir:
    lea r8, [w_codedir]
    mov rax, 0x8000000000000003
    mov [q_tmp2], rax
    cmp qword [q_root], 0
    je .no
    mov rcx, [q_root]
    lea rdx, [q_tmp]
    mov r9, [q_tmp2]
    mov r10d, 0x10              ; a directory
    mov rax, [rcx + F_OPEN]
    call efi
    test rax, rax
    jnz .no
    mov rcx, [q_tmp]
    mov rax, [rcx + F_CLOSE]
    call efi
    clc
    ret
.no:
    stc
    ret

; /save: the conversation as text to \chat.txt
save_chat:
    push rbx
    mov rdi, [u_save]           ; characters only
    mov rsi, [u_tr]
    mov ecx, [u_trlen]
.c:
    test ecx, ecx
    jz .w
    mov al, [rsi]
    stosb
    add rsi, 2
    dec ecx
    jmp .c
.w:
    mov rcx, rdi
    mov rsi, [u_save]
    sub rcx, rsi
    lea rdi, [w_chatfile]
    call write_file
    lea rsi, [s_saved_chat]
    jnc .ok
    lea rsi, [s_save_fail]
.ok:
    mov ah, K_DIM
    call tr_line
    pop rbx
    ret

; Code block EAX -> \code\blockNN.ext
save_block:
    push rbx
    push r12
    mov ebx, eax
    call make_code_dir
    imul r12, rbx, 16
    lea rax, [u_cb]
    add r12, rax                ; +0 start, +4 length, +8 language (8)
    mov rdi, [u_save]
    mov rsi, [u_tr]
    mov eax, [r12]
    lea rsi, [rsi + rax * 2]
    mov ecx, [r12 + 4]
.c:
    test ecx, ecx
    jz .name
    mov al, [rsi]
    stosb
    add rsi, 2
    dec ecx
    jmp .c
.name:
    mov r8, rdi                 ; length
    sub r8, [u_save]
    lea rdi, [u_fname]          ; \code\block07.c in UTF-16
    lea rsi, [w_codeblk]
.cp:
    lodsw
    test ax, ax
    jz .num
    stosw
    jmp .cp
.num:
    lea eax, [ebx + 1]
    xor edx, edx
    mov ecx, 10
    div ecx
    add eax, '0'
    stosw
    lea eax, [edx + '0']
    stosw
    mov ax, '.'
    stosw
    lea rsi, [r12 + 8]          ; extension from the language
    call lang_ext               ; -> RSI = ASCII extension
.ext:
    lodsb
    movzx eax, al
    stosw
    test eax, eax
    jnz .ext
    lea rdi, [u_fname]
    mov rsi, [u_save]
    mov rcx, r8
    call write_file
    jc .fail
    call sb_reset
    SB 'Saved to '
    lea rsi, [u_fname]
.sn:
    lodsw
    test ax, ax
    jz .sd
    call sb_c
    jmp .sn
.sd:
    lea rsi, [u_sb]
    mov ah, K_TOOL
    call notify
    jmp .r
.fail:
    lea rsi, [s_save_fail]
    mov ah, K_ERR
    call notify
.r:
    pop r12
    pop rbx
    ret

; RSI = language name (up to 8 bytes) -> RSI = file extension
lang_ext:
    push rdi
    push rbx
    lea rbx, [lang_tab]
.l:
    cmp byte [rbx], 0
    je .def
    mov rdi, rbx
    call str_eq8
    je .hit
.skip:                          ; next: "name\0ext\0"
    cmp byte [rbx], 0
    je .s2
    inc rbx
    jmp .skip
.s2:
    inc rbx
.s3:
    cmp byte [rbx], 0
    je .s4
    inc rbx
    jmp .s3
.s4:
    inc rbx
    jmp .l
.hit:
    cmp byte [rbx], 0
    je .h2
    inc rbx
    jmp .hit
.h2:
    lea rsi, [rbx + 1]
    jmp .r
.def:
    lea rsi, [w_txt]
.r:
    pop rbx
    pop rdi
    ret

; RSI = up to 8 bytes (zero-padded), RDI = zero-terminated -> ZF=1 if equal
str_eq8:
    push rcx
    push rax
    xor ecx, ecx
.l:
    mov al, [rdi + rcx]
    cmp ecx, 8
    jae .end
    mov ah, [rsi + rcx]
    or ah, 0x20
    test al, al
    jz .z
    cmp al, ah
    jne .r
    inc ecx
    jmp .l
.z:
    cmp byte [rsi + rcx], 0
    jmp .r
.end:
    test al, al
.r:
    pop rax
    pop rcx
    ret

; =============================================================================
;  The conversation text: characters with a colour each, broken into lines
;  to fit the chat window (at spaces where possible)
; =============================================================================
tr_clear:
    mov dword [u_trlen], 0
    mov dword [u_lnn], 1
    mov rax, [u_ln]
    mov dword [rax], 0
    mov dword [u_scroll], 0
    mov byte [u_chat_dirty], 1
    ret

tr_welcome:
    call tr_clear
    lea rsi, [s_welcome1]
    mov ah, K_QWEN
    call tr_line
    lea rsi, [s_welcome2]
    mov ah, K_DIM
    call tr_line
    cmp byte [u_tools], 0
    je .r
    lea rsi, [s_welcome3]
    mov ah, K_DIM
    call tr_line
.r:
    ret

; AL = character, AH = colour
tr_put:
    push rax
    push rbx
    push rcx
    push rdx
    push rdi
    push r8
    mov ecx, [u_trlen]
    cmp ecx, TR_MAX - 4
    jb .room
    push rax                    ; full: start again
    call tr_clear
    pop rax
    mov ecx, [u_trlen]
.room:
    mov rdi, [u_tr]
    mov [rdi + rcx * 2], ax
    inc ecx
    mov [u_trlen], ecx
    mov byte [u_chat_part], 1   ; only the lines from the last one down
    call tr_wrap
    pop r8
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

; After a character was added (ECX = new length, AL = it): new line if needed
tr_wrap:
    mov rdi, [u_ln]
    mov ebx, [u_lnn]
    mov edx, [rdi + rbx * 4 - 4] ; this line's start
    cmp al, 10
    je .new_after
    mov eax, ecx
    sub eax, edx                ; its length now
    cmp eax, [u_wrap]
    jbe .r
    mov rax, [u_tr]             ; too long: break after the last space
    lea r8d, [ecx - 2]
.sp:
    cmp r8d, edx
    jle .hard
    cmp byte [rax + r8 * 2], ' '
    je .soft
    dec r8d
    jmp .sp
.soft:
    lea ecx, [r8d + 1]
    jmp .new
.hard:
    dec ecx                     ; the new character starts the next line
    jmp .new
.new_after:
.new:
    cmp ebx, LN_MAX
    jae .r
    mov [rdi + rbx * 4], ecx
    inc dword [u_lnn]
.r:
    ret

; Lay the whole text out again (the window's width changed)
tr_relayout:
    push rbx
    push rcx
    push rdx
    push rdi
    push r12
    mov dword [u_lnn], 1
    mov rax, [u_ln]
    mov dword [rax], 0
    xor r12d, r12d
.l:
    cmp r12d, [u_trlen]
    jae .d
    lea ecx, [r12d + 1]
    mov rax, [u_tr]
    mov al, [rax + r12 * 2]
    call tr_wrap
    inc r12d
    jmp .l
.d:
    mov byte [u_chat_dirty], 1
    pop r12
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    ret

; RSI = zero-terminated, AH = colour
tr_str:
    push rsi
    push rax
.l:
    mov al, [rsi]
    test al, al
    jz .r
    call tr_put
    inc rsi
    jmp .l
.r:
    pop rax
    pop rsi
    ret

tr_line:                        ; the same and a new line
    call tr_str
    push rax
    mov al, 10
    call tr_put
    pop rax
    ret

tr_nl0:                         ; a new line unless at the start of one
    push rax
    push rbx
    mov eax, [u_trlen]
    test eax, eax
    jz .r
    mov rbx, [u_tr]
    cmp byte [rbx + rax * 2 - 2], 10
    je .r
    mov ax, 10
    call tr_put
.r:
    pop rbx
    pop rax
    ret

; ---- the model's text: UTF-8 to what the font has, code blocks found ------------
ans_reset:
    mov dword [u_utf], 0
    mov dword [u_bt], 0
    mov byte [u_incode], 0
    mov byte [u_langst], 0
    ret

; AL = one byte of a token
ans_byte:
    push rax
    push rcx
    movzx eax, al
    cmp dword [u_utf], 0
    je .first
    mov ecx, [u_cp]
    shl ecx, 6
    and eax, 0x3F
    or ecx, eax
    mov [u_cp], ecx
    dec dword [u_utf]
    jnz .r
    mov eax, ecx
    call ans_cp
    jmp .r
.first:
    cmp eax, 0x80
    jb .ascii
    cmp eax, 0xC0
    jb .r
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
    mov [u_utf], ecx
    mov [u_cp], eax
    jmp .r
.ascii:
    call ans_ascii
.r:
    pop rcx
    pop rax
    ret

ans_cp:                         ; EAX = code point: a look-alike or '?'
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
    call ans_ascii
    jmp .s
.unk:
    mov al, '?'
    call ans_ascii
.r:
    pop rsi
    ret

; AL = ASCII. ``` at the start of a line opens or closes a code block.
ans_ascii:
    push rax
    push rcx
    push rdx
    cmp al, 13
    je .r
    cmp al, 9
    je .tab
    cmp al, 10
    je .nl
    cmp al, 32
    jb .r
    cmp byte [u_langst], 0      ; the language after ```
    je .nolang
    mov ecx, [u_langlen]
    cmp ecx, 8
    jae .nolang
    lea rdx, [u_lang]
    mov [rdx + rcx], al
    inc dword [u_langlen]
.nolang:
    cmp al, '`'
    jne .other
    mov ecx, [u_bt]
    cmp ecx, -1
    je .put
    inc ecx
    mov [u_bt], ecx
    cmp ecx, 3
    jne .put
    mov dword [u_bt], -1
    mov ah, K_CODE
    call tr_put
    cmp byte [u_incode], 0
    jne .close
    mov byte [u_incode], 1      ; open: the language follows
    mov byte [u_langst], 1
    mov dword [u_langlen], 0
    mov qword [u_lang], 0
    jmp .r
.close:
    mov byte [u_incode], 0
    mov ecx, [u_cbn]            ; the block ends before this fence line
    cmp ecx, CB_MAX
    jae .r
    imul rcx, rcx, 16
    lea rdx, [u_cb]
    add rdx, rcx
    mov eax, [u_trlen]
    sub eax, 3
    sub eax, [rdx]
    jle .r
    mov [rdx + 4], eax
    inc dword [u_cbn]
    mov byte [u_panel_dirty], 1
    jmp .r
.other:
    mov dword [u_bt], -1
.put:
    mov ah, K_TEXT
    cmp byte [u_incode], 0
    je .p
    mov ah, K_CODE
.p:
    call tr_put
    jmp .r
.nl:
    mov dword [u_bt], 0
    mov ah, K_TEXT
    call tr_put
    cmp byte [u_langst], 0      ; end of the ``` line: the block starts here
    je .r
    mov byte [u_langst], 0
    mov ecx, [u_cbn]
    cmp ecx, CB_MAX
    jae .r
    imul rcx, rcx, 16
    lea rdx, [u_cb]
    add rdx, rcx
    mov eax, [u_trlen]
    mov [rdx], eax
    mov dword [rdx + 4], 0
    mov rax, [u_lang]
    mov [rdx + 8], rax
    jmp .r
.tab:
    mov dword [u_bt], -1
.t:
    mov al, ' '
    call .put_one
    mov eax, [u_trlen]          ; to a multiple of 4 in the line
    mov rcx, [u_ln]
    mov edx, [u_lnn]
    sub eax, [rcx + rdx * 4 - 4]
    test eax, 3
    jnz .t
.r:
    pop rdx
    pop rcx
    pop rax
    ret
.put_one:
    mov ah, K_TEXT
    cmp byte [u_incode], 0
    je .po
    mov ah, K_CODE
.po:
    jmp tr_put

; RSI = message, AH = colour: into the chat, or - while an answer is being
; written - into the chat window's header for a while
notify:
    cmp dword [u_state], ST_GEN
    je .hdr
    cmp dword [u_state], ST_PREFILL
    je .hdr
    jmp tr_line
.hdr:
    push rdi
    push rsi
    push rcx
    lea rdi, [u_notice]
    mov ecx, 70
.c:
    lodsb
    stosb
    test al, al
    jz .d
    loop .c
    mov byte [rdi], 0
.d:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [u_notice_t], rax
    mov byte [u_chat_dirty], 1
    pop rcx
    pop rsi
    pop rdi
    ret

cb_clear:
    mov dword [u_cbn], 0
    mov dword [u_cbsel], 0
    mov byte [u_panel_dirty], 1
    ret

; =============================================================================
;  Keys
; =============================================================================
; EAX = scan code << 16 | character
ui_key:
    push rbx
    mov ebx, eax
    shr ebx, 16                 ; scan code
    movzx eax, ax               ; character
    cmp ebx, SCN_ESC
    je .esc
    cmp ebx, SCN_F1
    jb .nf
    cmp ebx, SCN_F4
    ja .nf
    sub ebx, SCN_F1
    mov [u_panel], ebx
    mov byte [u_full], 1
    jmp .r
.nf:
    cmp ebx, SCN_PGUP
    je .pgup
    cmp ebx, SCN_PGDN
    je .pgdn
    cmp ebx, SCN_UP
    je .up
    cmp ebx, SCN_DOWN
    je .down
    cmp ebx, SCN_END
    je .end
    cmp ebx, SCN_RIGHT
    je .right
    cmp ebx, SCN_LEFT
    je .left
    cmp eax, 9
    je .tab
    cmp byte [u_focus], 0
    jne .panel
    cmp eax, 13
    je .enter
    cmp eax, 10
    je .enter
    cmp eax, 8
    je .bs
    cmp eax, 32
    jb .r
    cmp eax, 126
    ja .r
    mov ecx, [u_inlen]
    cmp ecx, LINE_MAX - 2
    jae .r
    mov rdx, [q_scr]
    mov [rdx + rcx], al
    inc dword [u_inlen]
    mov byte [u_chat_dirty], 1
    jmp .r
.bs:
    cmp dword [u_inlen], 0
    je .r
    dec dword [u_inlen]
    mov byte [u_chat_dirty], 1
    jmp .r
.enter:
    call send_input
    jmp .r
.esc:                           ; stops an answer; otherwise quits to
    cmp dword [u_state], ST_GEN ; the desktop's file manager
    je .stop
    cmp dword [u_state], ST_PREFILL
    je .stop
    api DESKTOP_NEXT
    mov byte [u_quit], 1
    jmp .r
.stop:
    mov byte [u_stop], 1
    jmp .r
.tab:
    xor byte [u_focus], 1
    mov byte [u_full], 1
    jmp .r
.pgup:
    mov eax, [u_rows]
    sub eax, 2
    jmp .scroll
.pgdn:
    mov eax, [u_rows]
    sub eax, 2
    neg eax
    jmp .scroll
.end:
    mov dword [u_scroll], 0
    mov byte [u_chat_dirty], 1
    jmp .r
.up:
    cmp byte [u_focus], 0
    jne .lup
    mov eax, 1
    jmp .scroll
.down:
    cmp byte [u_focus], 0
    jne .ldown
    mov eax, -1
.scroll:
    add eax, [u_scroll]
    jns .s1
    xor eax, eax
.s1:
    mov ecx, [u_lnn]            ; no further than the first line
    sub ecx, [u_rows]
    jns .s2
    xor ecx, ecx
.s2:
    cmp eax, ecx
    jle .s3
    mov eax, ecx
.s3:
    mov [u_scroll], eax
    mov byte [u_chat_dirty], 1
    jmp .r
.right:
    mov eax, 5
    jmp .nudge
.left:
    mov eax, -5
.nudge:
    cmp byte [u_focus], 0
    je .r
    cmp dword [u_panel], P_HW
    jne .r
    call fan_nudge
    jmp .r
.lup:
    call list_ptr               ; -> RDI = selection, ECX = entries
    cmp dword [rdi], 0
    je .r
    dec dword [rdi]
    mov byte [u_panel_dirty], 1
    jmp .r
.ldown:
    call list_ptr
    mov eax, [rdi]
    inc eax
    cmp eax, ecx
    jae .r
    mov [rdi], eax
    mov byte [u_panel_dirty], 1
    jmp .r
.panel:                         ; keys for the panel's list
    cmp eax, 32                 ; typing: the keys go back to the chat
    jb .pk
    cmp eax, 126
    ja .pk
    mov byte [u_focus], 0
    mov byte [u_full], 1
    mov ecx, [u_inlen]
    cmp ecx, LINE_MAX - 2
    jae .r
    mov rdx, [q_scr]
    mov [rdx + rcx], al
    inc dword [u_inlen]
    jmp .r
.pk:
    cmp eax, 13
    jne .r
    cmp dword [u_panel], P_CODE
    je .savecb
    cmp dword [u_panel], P_HW
    jne .r
    call fan_enter
    jmp .r
.savecb:
    mov eax, [u_cbsel]
    cmp eax, [u_cbn]
    jae .r
    call save_block
    jmp .r
.r:
    pop rbx
    ret

list_ptr:                       ; the panel's list -> RDI = selection, ECX = size
    lea rdi, [u_cbsel]
    mov ecx, [u_cbn]
    cmp dword [u_panel], P_HW
    jne .r
    lea rdi, [u_hwsel]
    mov ecx, FM_N
    cmp byte [u_fan_ok], 0
    jne .r
    mov ecx, 1
.r:
    ret

; =============================================================================
;  Measuring: CPU sensors (Intel MSRs, only when CPUID says they exist),
;  memory, compute use
; =============================================================================
sensors_init:
    push rbx
    lea rdi, [u_brand]          ; brand string
    mov esi, 0x80000002
.b:
    mov eax, esi
    cpuid
    stosd
    mov eax, ebx
    stosd
    mov eax, ecx
    stosd
    mov eax, edx
    stosd
    inc esi
    cmp esi, 0x80000004
    jbe .b
    mov byte [rdi], 0
    lea rsi, [u_brand]          ; trim leading spaces
.t:
    cmp byte [rsi], ' '
    jne .tk
    inc rsi
    jmp .t
.tk:
    lea rdi, [u_brand]
.tc:
    lodsb
    stosb
    test al, al
    jnz .tc
    xor eax, eax                ; vendor
    cpuid
    cmp ebx, 'Genu'
    jne .r
    cmp edx, 'ineI'
    jne .r
    cmp ecx, 'ntel'
    jne .r
    mov eax, 1
    cpuid
    mov ecx, eax                ; family 6 model
    shr ecx, 8
    and ecx, 0xF
    cmp ecx, 6
    jne .r
    mov ebx, eax
    shr ebx, 4
    and ebx, 0xF
    shr eax, 12
    and eax, 0xF0
    or ebx, eax                 ; model
    mov [u_model], ebx
    mov eax, 6
    cpuid
    test eax, 1                 ; digital thermal sensor
    jz .noth
    mov byte [u_has_dts], 1
    test eax, 1 << 6            ; package sensor
    jz .noth
    mov byte [u_has_ptm], 1
.noth:
    test ecx, 1                 ; APERF / MPERF
    jz .nofreq
    mov byte [u_has_aperf], 1
.nofreq:
    mov dword [u_tjmax], 100
    cmp dword [u_model], 0x1A   ; Nehalem and later have the target MSR
    jb .rapl
    cmp byte [u_has_dts], 0
    je .rapl
    mov ecx, 0x1A2
    rdmsr
    shr eax, 16
    and eax, 0xFF
    cmp eax, 50
    jb .rapl
    mov [u_tjmax], eax
.rapl:
    lea rsi, [rapl_models]      ; package energy counter
.rm:
    movzx eax, byte [rsi]
    test eax, eax
    jz .samp
    inc rsi
    cmp eax, [u_model]
    jne .rm
    mov byte [u_has_rapl], 1
    mov ecx, 0x606
    rdmsr
    shr eax, 8
    and eax, 0x1F
    mov [u_eunit], eax
.samp:
    call sensors_read
.r:
    pop rbx
    ret

; Temperature, average clock and power since the last call
sensors_read:
    push rbx
    push r12
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    mov rbx, rax
    sub rbx, [u_sens_t]         ; ticks since last time
    mov [u_sens_t], r12
    cmp byte [u_has_dts], 0
    je .nt
    mov ecx, 0x19C
    cmp byte [u_has_ptm], 0
    je .th
    mov ecx, 0x1B1
.th:
    rdmsr
    shr eax, 16
    and eax, 0x7F
    mov ecx, [u_tjmax]
    sub ecx, eax
    mov [u_temp], ecx
.nt:
    cmp byte [u_has_aperf], 0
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
    sub rcx, [u_mperf]
    mov rax, r9
    sub rax, [u_aperf]
    mov [u_mperf], r8
    mov [u_aperf], r9
    test rcx, rcx
    jz .nf
    xor edx, edx                ; MHz = TSC rate * dAPERF / dMPERF
    mov r8, rcx
    mul qword [q_hz]
    div r8
    xor edx, edx
    mov ecx, 1000000
    div rcx
    mov [u_mhz], eax
.nf:
    cmp byte [u_has_rapl], 0
    je .r
    mov ecx, 0x611
    rdmsr
    mov ecx, eax
    sub ecx, [u_energy]         ; (32 bits, wraps)
    mov [u_energy], eax
    test rbx, rbx
    jz .r
    mov eax, ecx                ; W*10 = dE / 2^unit * 10 * hz / ticks
    imul rax, rax, 10
    mul qword [q_hz]
    div rbx
    mov ecx, [u_eunit]
    shr rax, cl
    cmp eax, 5000
    ja .r                       ; the first sample is meaningless
    mov [u_watts10], eax
.r:
    pop r12
    pop rbx
    ret

; Total memory and what is free now, from the UEFI memory map
meminfo:
    push rbx
    push r12
    mov qword [q_tmp], 0x10000  ; map size
    lea rcx, [q_tmp]
    mov rdx, [u_save]           ; (a scratch buffer)
    lea r8, [q_tmp2]            ; map key
    lea r9, [u_dsize]           ; descriptor size
    lea r10, [u_dver]
    mov rax, [q_bs]
    mov rax, [rax + 56]         ; GetMemoryMap
    call efi
    test rax, rax
    jnz .r
    mov rsi, [u_save]
    mov rcx, [q_tmp]
    add rcx, rsi
    xor ebx, ebx                ; total
    xor r12d, r12d              ; free
.l:
    cmp rsi, rcx
    jae .d
    mov eax, [rsi]              ; type
    mov rdx, [rsi + 24]         ; pages
    shl rdx, 12
    cmp eax, 7                  ; conventional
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
    add rsi, [u_dsize]
    jmp .l
.d:
    mov [u_ram], rbx
    mov [u_free], r12
.r:
    pop r12
    pop rbx
    ret

; Every 5 s, when AsmOS was started from the network, tell the AsmOS Netboot
; app how this PC is doing: "qwen READY | Q3_K | 12.3 tok/s | ctx 87/32768 | 54 C"
net_status:
    cmp byte [u_net_off], 0
    jne .ret
    inc dword [u_net_n]
    cmp dword [u_net_n], 5
    jb .ret
    mov dword [u_net_n], 0
    push rax
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    push r12
    push r13
    push r14
    push r15
    mov r15, [q_api]
    call sb_reset
    SB 'qwen '
    mov eax, [u_state]
    lea rcx, [state_names]
    mov eax, [rcx + rax * 4]
    lea rsi, [rcx + rax]
    call sb_s
    SB ' | '
    mov ecx, LG_WTYPE
    LLM llm_get
    lea rsi, [s_wq4]
    cmp eax, 11
    jne .wq
    lea rsi, [s_wq3]
.wq:
    call sb_s
    SB ' | '
    mov eax, [u_last_rate]
    cmp dword [u_state], ST_GEN
    jne .rt
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rcx, rax
    sub rcx, [q_t1]
    mov eax, [u_gen]
    call rate10
.rt:
    call sb_dec1
    SB ' tok/s | ctx '
    mov eax, [q_pos]
    call sb_dec
    SB '/'
    mov eax, [q_ctx]
    call sb_dec
    cmp dword [u_temp], 0
    je .nt
    SB ' | '
    mov eax, [u_temp]
    call sb_dec
    SB ' C'
.nt:
    lea rdi, [u_sb]
    api NET_REPORT
    test eax, eax
    jz .sent
    mov byte [u_net_off], 1     ; not started from the network: stop asking
.sent:
    pop r15
    pop r14
    pop r13
    pop r12
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    pop rax
.ret:
    ret

; Every SAMPLE_MS: sensors, the compute-use graph, top bar and panel
ui_periodic:
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rcx, rax
    sub rcx, [u_sample_t]
    mov rax, [q_hz]
    imul rax, rax, SAMPLE_MS
    xor edx, edx
    mov r8d, 1000
    div r8
    cmp rcx, rax
    jb .r
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [u_sample_t], rax
    mov rax, [u_busy]           ; % of the time the engine was running
    mov qword [u_busy], 0
    imul rax, rax, 100
    xor edx, edx
    div rcx
    cmp eax, 100
    jbe .u
    mov eax, 100
.u:
    lea rdi, [u_hutil]
    call hist_push
    call sensors_read
    call net_status
    mov byte [u_top_dirty], 1
    cmp byte [u_notice], 0      ; a header notice goes after 6 s
    je .nn
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [u_notice_t]
    mov rcx, [q_hz]
    imul rcx, rcx, 6
    cmp rax, rcx
    jb .nn
    mov byte [u_chat_dirty], 1
.nn:
    call fan_update
    cmp dword [u_panel], P_HUD
    je .p
    cmp dword [u_panel], P_HW
    je .p
    cmp dword [u_panel], P_SYS
    jne .r
.p:
    mov byte [u_panel_dirty], 1
.r:
    ret

hist_rate:                      ; EAX = tokens/s * 10 -> speed history
    lea rdi, [u_hrate]
; RDI = history (HIST_N dwords, oldest first), EAX = new sample
hist_push:
    push rsi
    push rcx
    push rax
    lea rsi, [rdi + 4]
    mov ecx, HIST_N - 1
    rep movsd
    pop rax
    mov [rdi], eax
    pop rcx
    pop rsi
    ret

; =============================================================================
;  Layout and drawing
; =============================================================================
ui_layout:
    push rbx
    api SCREEN_SIZE
    mov [u_sw], eax
    mov [u_sh], edx
    mov ecx, eax                ; chat: 60 % of the width
    sub ecx, 3 * UI_M
    imul ecx, ecx, 60
    mov eax, ecx
    xor edx, edx
    mov ecx, 100
    div ecx
    mov dword [u_chat], UI_M
    mov dword [u_chat + 4], TOP_H + UI_M
    mov [u_chat + 8], eax
    mov ecx, [u_sh]
    sub ecx, TOP_H + BOT_H + 2 * UI_M
    mov [u_chat + 12], ecx
    lea edx, [eax + 2 * UI_M]
    mov [u_pan], edx
    mov dword [u_pan + 4], TOP_H + UI_M
    mov ebx, [u_sw]
    sub ebx, edx
    sub ebx, UI_M
    mov [u_pan + 8], ebx
    mov [u_pan + 12], ecx
    lea rax, [s_chat_title]
    mov [u_chat + 16], rax
    pop rbx
    ret

; Redraw what changed
ui_redraw:
    cmp byte [u_full], 0
    jne ui_draw_all
    cmp byte [u_top_dirty], 0
    je .c
    call draw_top
    mov byte [u_top_dirty], 0
.c:
    cmp byte [u_chat_dirty], 0
    je .part
    call draw_chat
    mov byte [u_chat_dirty], 0
    mov byte [u_chat_part], 0
    jmp .p
.part:
    cmp byte [u_chat_part], 0
    je .p
    call draw_chat_tail
    mov byte [u_chat_part], 0
.p:
    cmp byte [u_panel_dirty], 0
    je .r
    call draw_panel
    mov byte [u_panel_dirty], 0
.r:
    ret

ui_draw_all:
    push rbx
    mov byte [u_full], 0
    lea rdi, [u_col]
    api UI_COLORS
    api UI_DESKTOP
    mov edi, [u_sh]             ; bottom bar: keys and commands
    sub edi, BOT_H
    mov esi, BOT_H
    mov edx, 1
    api UI_BAR
    mov ebx, eax
    mov edi, 12
    mov esi, [u_sh]
    sub esi, BOT_H - 5
    lea rdx, [s_keys]
    mov ecx, 70
    mov r8d, ebx
    mov r9, -1
    api UI_TEXT
    mov edi, [u_sw]
    sub edi, 12 + 8 * s_cmds_len
    lea rdx, [s_cmds]
    mov ecx, s_cmds_len
    api UI_TEXT
    mov eax, [u_focus]          ; the chat window (active when it has the keys)
    xor eax, 1
    and eax, 1
    mov [u_chat + 24], eax
    lea rdi, [u_chat]
    api UI_FRAME
    mov eax, [u_chat + 36]      ; text area: columns and rows
    sub eax, 16
    shr eax, 3
    cmp eax, 20
    jge .w
    mov eax, 20
.w:
    cmp eax, [u_wrap]
    je .samew
    mov [u_wrap], eax
    call tr_relayout
.samew:
    mov eax, [u_chat + 40]
    sub eax, 20 + 30
    shr eax, 4
    cmp eax, 3
    jge .h
    mov eax, 3
.h:
    mov [u_rows], eax
    movzx eax, byte [u_focus]   ; the panel
    mov [u_pan + 24], eax
    mov eax, [u_panel]
    lea rcx, [panel_titles]
    mov eax, [rcx + rax * 4]
    lea rcx, [panel_titles]
    add rax, rcx
    mov [u_pan + 16], rax
    lea rdi, [u_pan]
    api UI_FRAME
    call draw_top_noflush
    call draw_chat_noflush
    call draw_panel_noflush
    xor edi, edi
    xor esi, esi
    mov edx, [u_sw]
    mov ecx, [u_sh]
    api UI_FLUSH
    mov byte [u_top_dirty], 0
    mov byte [u_chat_dirty], 0
    mov byte [u_chat_part], 0
    mov byte [u_panel_dirty], 0
    pop rbx
    ret

; ---- small drawing helpers ------------------------------------------------------
; EDI x, ESI y, EDX w, ECX h, R8D colour
rect:
    push rax
    api RECT
    pop rax
    ret

; RDX = text at EDI, ESI in colour R8D (no background), at most ECX chars
text:
    push r9
    mov r9, -1
    api UI_TEXT
    pop r9
    ret

; u_sb at EDI, ESI in colour R8D
text_sb:
    push rdx
    push rcx
    lea rdx, [u_sb]
    mov ecx, 200
    call text
    pop rcx
    pop rdx
    ret

; Colour of K_* number EAX in the look in use
kcolor:
    push rcx
    lea rcx, [kmap]
    movzx eax, byte [rcx + rax]
    cmp eax, 0xFF
    jne .c
    mov eax, 0xE04848
    pop rcx
    ret
.c:
    lea rcx, [u_col]
    mov eax, [rcx + rax * 4]
    pop rcx
    ret

; A bar: EDI x, ESI y, EDX w, ECX h, EAX = filled part 0..1000, R8D colour
meter:
    push rax
    push rdx
    push r8
    push r9
    mov r9d, eax
    push r8
    mov r8d, [u_col + 40]       ; track
    call rect
    pop r8
    mov eax, edx                ; filled width
    imul eax, r9d
    push rdx
    xor edx, edx
    push rcx
    mov ecx, 1000
    div ecx
    pop rcx
    pop rdx
    mov edx, eax
    test edx, edx
    jz .r
    call rect
.r:
    pop r9
    pop r8
    pop rdx
    pop rax
    ret

; Section heading at EDI, ESI with a line after it, ECX = width (pixels);
; RDX = text
heading:
    push rdi
    push rsi
    push rcx
    push r8
    push rdx
    mov r8d, [u_col + 4]        ; highlight
    push rcx
    mov ecx, 60
    call text
    pop rcx
    call g_len                  ; RDX -> EAX
    shl eax, 3
    add eax, 8
    add edi, eax
    sub ecx, eax
    jle .r
    mov edx, ecx
    add esi, 8
    mov ecx, 1
    mov r8d, [u_col + 36]       ; separator
    call rect
.r:
    pop rdx
    pop r8
    pop rcx
    pop rsi
    pop rdi
    ret

g_len:
    xor eax, eax
.l:
    cmp byte [rdx + rax], 0
    je .r
    inc eax
    jmp .l
.r:
    ret

; ---- top bar --------------------------------------------------------------------
draw_top:
    call draw_top_noflush
    xor edi, edi
    xor esi, esi
    mov edx, [u_sw]
    mov ecx, TOP_H
    api UI_FLUSH
    ret

draw_top_noflush:
    push rbx
    push r12
    push r13
    xor edi, edi
    mov esi, TOP_H
    xor edx, edx
    api UI_BAR
    mov r12d, eax               ; text colour on the bar
    UITXT 12, 4, 'AsmOS', r12d
    UITXT 12, 20, 'Qwen', r12d
    mov r8d, r12d               ; line 1: CPU, memory
    call sb_reset
    SB 'CPU '
    cmp dword [u_temp], 0
    je .t1
    mov eax, [u_temp]
    call sb_dec
    SB 'C '
.t1:
    cmp dword [u_mhz], 0
    je .t2
    mov eax, [u_mhz]
    add eax, 50
    xor edx, edx
    mov ecx, 100
    div ecx
    call sb_dec1
    SB 'GHz '
.t2:
    cmp dword [u_watts10], 0
    je .t3
    mov eax, [u_watts10]
    call sb_dec1
    SB 'W '
.t3:
    mov eax, [q_nworkers]
    inc eax
    call sb_dec
    SB ' cores | RAM '
    mov rax, [q_total]
    add rax, [q_worksz]
    call sb_size
    SB ' of '
    mov rax, [u_ram]
    call sb_size
    mov edi, 70
    mov esi, 4
    call text_sb_clip
    call sb_reset               ; line 2: speed, context, clock
    mov eax, [u_last_rate]
    cmp dword [u_state], ST_GEN
    jne .r2
    mov eax, [u_gen]            ; live rate while answering
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rcx, rax
    sub rcx, [q_t1]
    mov eax, [u_gen]
    call rate10
.r2:
    call sb_dec1
    SB ' tok/s | CTX '
    mov eax, [q_pos]
    call sb_dec
    SB '/'
    mov eax, [q_ctx]
    shr eax, 10
    call sb_dec
    SB 'K | '
    call sb_clock
    mov edi, 70
    mov esi, 20
    call text_sb_clip
    ; right side: status, focus, panel tabs (right to left)
    mov r13d, [u_sw]
    sub r13d, 12
    mov eax, [u_state]
    lea rcx, [state_names]
    mov eax, [rcx + rax * 4]
    cmp byte [u_warm], 0
    je .sn
    mov eax, s_st_warm - state_names
.sn:
    lea rdx, [state_names]
    add rdx, rax
    mov eax, K_QWEN
    cmp dword [u_state], ST_IDLE
    jne .sc
    cmp byte [u_warm], 0
    jne .sc
    mov eax, K_TOOL
.sc:
    call kcolor
    mov r8d, eax
    call tab_box                ; RDX text, R8D colour, R13D right edge
    lea rdx, [s_focus_chat]
    cmp byte [u_focus], 0
    je .fc
    lea rdx, [s_focus_panel]
.fc:
    mov r8d, [u_col + 4]
    call tab_box
    sub r13d, 8
    mov ebx, 3                  ; tabs F4 .. F1
.tb:
    lea rcx, [tab_names]
    mov edx, [rcx + rbx * 4]
    add rdx, rcx
    mov r8d, [u_col]
    xor r9d, r9d
    cmp ebx, [u_panel]
    jne .tn
    mov r9d, 1                  ; the open one: selected
.tn:
    call tab_box_sel
    dec ebx
    jns .tb
    mov [u_top_right], r13d
    pop r13
    pop r12
    pop rbx
    ret

; u_sb at EDI, ESI in R8D, clipped to end before the tabs
text_sb_clip:
    push rcx
    push rdx
    mov ecx, [u_top_right]
    test ecx, ecx
    jnz .c
    mov ecx, [u_sw]
    shr ecx, 1
.c:
    sub ecx, edi
    sub ecx, 8
    jle .r
    shr ecx, 3
    lea rdx, [u_sb]
    call text
.r:
    pop rdx
    pop rcx
    ret

; RDX = text, R8D = colour: a box ending at R13D (moved left past it)
tab_box:
    xor r9d, r9d
; R9D = 1: drawn selected
tab_box_sel:
    push rdi
    push rsi
    push rcx
    push rax
    call g_len
    lea ecx, [eax * 8 + 16]     ; width
    sub r13d, ecx
    mov edi, r13d
    mov esi, 6
    push rdx
    mov edx, ecx
    mov ecx, 28
    push r8
    mov r8d, [u_col + 20]       ; panel colour, a line around it
    test r9d, r9d
    jz .bg
    mov r8d, [u_col + 24]       ; selection
.bg:
    call rect
    mov r8d, [u_col + 36]
    push rcx
    mov ecx, 1
    call rect                   ; top line
    add esi, 27
    call rect                   ; bottom line
    pop rcx
    sub esi, 27
    pop r8
    pop rdx
    add edi, 8
    add esi, 6
    test r9d, r9d
    jz .t
    mov r8d, [u_col + 32]       ; selected text
.t:
    mov ecx, 30
    call text
    sub r13d, 6
    pop rax
    pop rcx
    pop rsi
    pop rdi
    ret

; ---- chat window ----------------------------------------------------------------
draw_chat:
    call draw_chat_noflush
    mov edi, [u_chat + 28]
    mov esi, [u_chat + 32]
    mov edx, [u_chat + 36]
    mov ecx, [u_chat + 40]
    api UI_FLUSH
    ret

draw_chat_noflush:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov edi, [u_chat + 28]      ; clear the content area
    mov esi, [u_chat + 32]
    mov edx, [u_chat + 36]
    mov ecx, [u_chat + 40]
    mov r8d, [u_col + 20]
    call rect
    call sb_reset               ; header: context size, tools, sampling
    mov eax, [q_ctx]
    shr eax, 10
    call sb_dec
    SB 'K | TOOLS:'
    lea rsi, [w_on_u]
    cmp byte [u_tools], 0
    jne .tl
    lea rsi, [w_off_u]
.tl:
    call sb_s
    SB ' | '
    lea rsi, [w_greedy_u]
    cmp dword [q_sp + SP_TEMP], 0
    je .gr
    lea rsi, [w_sample_u]
.gr:
    call sb_s
    cmp dword [u_scroll], 0
    je .ns
    SB ' | SCROLLED'
.ns:
    cmp byte [u_notice], 0      ; a recent notice on the left
    je .nonote
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [u_notice_t]
    mov rcx, [q_hz]
    imul rcx, rcx, 6
    cmp rax, rcx
    jb .note
    mov byte [u_notice], 0
    jmp .nonote
.note:
    mov edi, [u_chat + 28]
    add edi, 8
    mov esi, [u_chat + 32]
    add esi, 2
    lea rdx, [u_notice]
    mov ecx, 70
    mov eax, K_TOOL
    call kcolor
    mov r8d, eax
    call text
.nonote:
    call g_len_sb               ; right-aligned
    shl eax, 3
    mov edi, [u_chat + 28]
    add edi, [u_chat + 36]
    sub edi, eax
    sub edi, 8
    mov esi, [u_chat + 32]
    add esi, 2
    mov r8d, [u_col + 8]
    call text_sb
    mov edi, [u_chat + 28]      ; and a line under it
    add edi, 4
    mov esi, [u_chat + 32]
    add esi, 19
    mov edx, [u_chat + 36]
    sub edx, 8
    mov ecx, 1
    mov r8d, [u_col + 36]
    call rect
    ; the conversation: the last u_rows lines, less the scroll
    mov ebx, [u_lnn]
    sub ebx, [u_scroll]
    sub ebx, [u_rows]
    jns .top
    xor ebx, ebx
.top:
    mov [u_dtop], ebx           ; for draw_chat_tail
    mov eax, [u_lnn]
    mov [u_dlnn], eax
    mov r12d, [u_chat + 32]     ; y
    add r12d, 24
    xor r13d, r13d              ; rows drawn
.row:
    cmp r13d, [u_rows]
    jae .input
    cmp ebx, [u_lnn]
    jae .input
    call draw_line              ; line EBX at R12D
    inc ebx
    inc r13d
    add r12d, 16
    jmp .row
.input:                         ; the line being typed, at the bottom
    mov edi, [u_chat + 28]
    add edi, 4
    mov esi, [u_chat + 32]
    add esi, [u_chat + 40]
    sub esi, 26
    mov edx, [u_chat + 36]
    sub edx, 8
    mov ecx, 1
    mov r8d, [u_col + 36]
    call rect
    add esi, 6
    mov eax, K_YOU
    call kcolor
    mov r8d, eax
    mov edi, [u_chat + 28]
    add edi, 8
    lea rdx, [s_you]
    mov ecx, 10
    call text
    add edi, 40
    mov eax, [u_wrap]           ; what fits: the end of the line
    sub eax, 7
    mov ecx, [u_inlen]
    mov rdx, [q_scr]
    cmp ecx, eax
    jbe .fits
    sub ecx, eax
    add rdx, rcx
    mov ecx, eax
.fits:
    push rcx
    mov rax, [q_scr]            ; (zero-terminate for the call)
    mov r9d, [u_inlen]
    mov byte [rax + r9], 0
    mov eax, K_INPUT
    call kcolor
    mov r8d, eax
    call text
    pop rcx
    shl ecx, 3                  ; cursor block
    add edi, ecx
    mov edx, 8
    mov ecx, 16
    cmp byte [u_focus], 0
    jne .nocur
    mov r8d, [u_col + 4]
    call rect
.nocur:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Text was added at the end: draw only the last line shown before and the
; new ones, and copy just those rows to the screen. Anything else (the view
; moved, lines went away) redraws the whole window.
draw_chat_tail:
    push rbx
    push r12
    push r13
    push r14
    mov ebx, [u_lnn]            ; first line in view, as in draw_chat_noflush
    sub ebx, [u_scroll]
    sub ebx, [u_rows]
    jns .t
    xor ebx, ebx
.t:
    cmp ebx, [u_dtop]
    jne .all
    mov eax, [u_lnn]
    cmp eax, [u_dlnn]
    jb .all
    mov r14d, ebx               ; R14D = end: min(lines, top + rows)
    add r14d, [u_rows]
    cmp r14d, eax
    jbe .e
    mov r14d, eax
.e:
    mov r13d, [u_dlnn]          ; R13D = first line to draw: the old last one
    mov [u_dlnn], eax
    dec r13d
    cmp r13d, ebx
    jge .s
    mov r13d, ebx
.s:
    cmp r13d, r14d
    jge .done
    mov r12d, r13d              ; R12D = its y
    sub r12d, ebx
    shl r12d, 4
    add r12d, [u_chat + 32]
    add r12d, 24
    mov [u_ty], r12d
    mov edi, [u_chat + 28]      ; clear those rows
    mov esi, r12d
    mov edx, [u_chat + 36]
    mov ecx, r14d
    sub ecx, r13d
    shl ecx, 4
    mov [u_th], ecx
    mov r8d, [u_col + 20]
    call rect
    mov ebx, r13d
.l:
    call draw_line              ; line EBX at R12D
    inc ebx
    add r12d, 16
    cmp ebx, r14d
    jb .l
    mov edi, [u_chat + 28]
    mov esi, [u_ty]
    mov edx, [u_chat + 36]
    mov ecx, [u_th]
    api UI_FLUSH
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.all:
    pop r14
    pop r13
    pop r12
    pop rbx
    jmp draw_chat

; Line EBX of the conversation at y = R12D, a run of characters per colour
draw_line:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rax, [u_ln]
    mov r13d, [rax + rbx * 4]   ; start
    lea ecx, [ebx + 1]
    mov r14d, [u_trlen]         ; end
    cmp ecx, [u_lnn]
    jae .e
    mov r14d, [rax + rcx * 4]
.e:
    mov eax, [u_chat + 28]      ; x (R15 is the API table)
    add eax, 8
    mov [u_lx], eax
.run:
    cmp r13d, r14d
    jae .r
    mov rsi, [u_tr]             ; a run of one colour into u_run
    movzx eax, byte [rsi + r13 * 2 + 1]
    mov r9d, eax
    xor ecx, ecx
    lea rdi, [u_run]
.c:
    cmp r13d, r14d
    jae .draw
    mov ax, [rsi + r13 * 2]
    movzx edx, ah
    cmp edx, r9d
    jne .draw
    cmp al, 10
    je .skipnl
    mov [rdi + rcx], al
    inc ecx
.skipnl:
    inc r13d
    cmp ecx, 250
    jb .c
.draw:
    test ecx, ecx
    jz .run
    mov byte [rdi + rcx], 0
    push rcx
    mov eax, r9d
    call kcolor
    mov r8d, eax
    mov edi, [u_lx]
    mov esi, r12d
    lea rdx, [u_run]
    call text
    pop rcx
    shl ecx, 3
    add [u_lx], ecx
    jmp .run
.r:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

g_len_sb:
    push rdx
    lea rdx, [u_sb]
    call g_len
    pop rdx
    ret

; ---- the panel --------------------------------------------------------------------
draw_panel:
    call draw_panel_noflush
    mov edi, [u_pan + 28]
    mov esi, [u_pan + 32]
    mov edx, [u_pan + 36]
    mov ecx, [u_pan + 40]
    api UI_FLUSH
    ret

draw_panel_noflush:
    push rbx
    mov edi, [u_pan + 28]
    mov esi, [u_pan + 32]
    mov edx, [u_pan + 36]
    mov ecx, [u_pan + 40]
    mov r8d, [u_col + 20]
    call rect
    mov eax, [u_pan + 28]       ; the area inside, with a little space
    add eax, 8
    mov [u_px], eax
    mov eax, [u_pan + 32]
    add eax, 6
    mov [u_py], eax
    mov eax, [u_pan + 36]
    sub eax, 16
    mov [u_pw], eax
    mov eax, [u_pan + 32]
    add eax, [u_pan + 40]
    sub eax, 4
    mov [u_pbot], eax
    mov eax, [u_panel]
    cmp eax, P_CODE
    je .code
    cmp eax, P_SYS
    je .sys
    cmp eax, P_HW
    je .th
    call panel_hud
    jmp .r
.code:
    call panel_code
    jmp .r
.sys:
    call panel_sys
    jmp .r
.th:
    call panel_hw
.r:
    pop rbx
    ret

; Is there room for ECX more pixels at u_py? CF=1 if not
room:
    push rax
    mov eax, [u_py]
    add eax, ecx
    cmp eax, [u_pbot]
    pop rax
    ja .no
    clc
    ret
.no:
    stc
    ret

; u_sb as a panel line (dim label colour for the first ECX chars... kept
; simple: whole line in R8D), then down a line
pline:
    push rcx
    mov ecx, 16
    call room
    jc .r
    push rdi
    push rsi
    mov edi, [u_px]
    mov esi, [u_py]
    push rcx
    mov ecx, [u_pw]
    shr ecx, 3
    lea rdx, [u_sb]
    call text
    pop rcx
    pop rsi
    pop rdi
    add dword [u_py], 16
.r:
    pop rcx
    ret

; RDX = heading text at u_py
phead:
    push rcx
    mov ecx, 22
    call room
    jc .r
    add dword [u_py], 4
    push rdi
    push rsi
    mov edi, [u_px]
    mov esi, [u_py]
    mov ecx, [u_pw]
    call heading
    pop rsi
    pop rdi
    add dword [u_py], 18
.r:
    pop rcx
    ret

; ---- F1: HUD ------------------------------------------------------------------------
panel_hud:
    push rbx
    push r12
    lea rdx, [s_h_cpu]
    call phead
    call sb_reset
    lea rsi, [u_brand]
    call sb_s
    mov r8d, [u_col]
    call pline
    call sb_reset
    mov eax, [q_nworkers]
    inc eax
    call sb_dec
    SB ' cores at work | AVX2 FMA F16C | '
    lea rsi, [w_mwait]
    bt dword [q_cpu1c], 3
    jc .mw
    lea rsi, [w_spin]
.mw:
    call sb_s
    mov r8d, [u_col + 8]
    call pline
    ; temperature bar
    cmp byte [u_has_dts], 0
    je .notemp
    mov ecx, 18
    call room
    jc .done
    UITXT_P 'TEMP'
    mov eax, [u_temp]
    imul eax, eax, 1000
    xor edx, edx
    div dword [u_tjmax]
    mov r8d, [u_col + 16]       ; mark colour; red when hot
    cmp dword [u_temp], 85
    jb .tc
    mov r8d, 0xFF5050
.tc:
    call pmeter
    call sb_reset
    mov eax, [u_temp]
    call sb_dec
    SB ' C (max '
    mov eax, [u_tjmax]
    call sb_dec
    SB ')'
    call pmeter_label
.notemp:
    cmp dword [u_mhz], 0
    je .nofreq
    call sb_reset
    SB 'CLOCK  '
    mov eax, [u_mhz]
    call sb_dec
    SB ' MHz average while running'
    cmp dword [u_watts10], 0
    je .fl
    SB ' | '
    mov eax, [u_watts10]
    call sb_dec1
    SB ' W package'
.fl:
    mov r8d, [u_col]
    call pline
.nofreq:
    ; compute use history
    lea rdx, [s_h_util]
    call phead
    lea rsi, [u_hutil]
    mov eax, 100
    mov r8d, [u_col + 12]
    mov ecx, 64
    call graph
    jc .done
    call sb_reset
    SB 'ENGINE BUSY  '
    mov eax, [u_hutil + (HIST_N - 1) * 4]
    call sb_dec
    SB ' % of the time (all cores share each token)'
    mov r8d, [u_col + 8]
    call pline
    ; memory
    lea rdx, [s_h_mem]
    call phead
    mov ecx, 18
    call room
    jc .done
    UITXT_P 'RAM'
    mov rax, [q_total]          ; model + work of the total
    add rax, [q_worksz]
    imul rax, rax, 1000
    xor edx, edx
    mov rcx, [u_ram]
    test rcx, rcx
    jz .done
    div rcx
    mov r8d, [u_col + 4]
    call pmeter
    call sb_reset
    mov rax, [q_total]
    add rax, [q_worksz]
    call sb_size
    SB ' / '
    mov rax, [u_ram]
    call sb_size
    call pmeter_label
    call sb_reset
    SB 'WEIGHTS '
    mov rax, [q_total]
    call sb_size
    SB ' | KV+WORK '
    mov rax, [q_worksz]
    call sb_size
    SB ' | FREE '
    mov rax, [u_free]
    call sb_size
    mov r8d, [u_col + 8]
    call pline
    ; inference
    lea rdx, [s_h_inf]
    call phead
    mov ecx, 52
    call room
    jc .done
    call sb_reset
    mov eax, [u_last_rate]
    cmp dword [u_state], ST_GEN
    jne .lr
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rcx, rax
    sub rcx, [q_t1]
    mov eax, [u_gen]
    call rate10
.lr:
    call sb_dec1
    lea rdx, [u_sb]
    mov edi, [u_px]
    mov esi, [u_py]
    mov ecx, 3
    mov eax, K_TOOL
    call kcolor
    mov r8d, eax
    api UI_BIG
    call g_len_sb
    imul eax, eax, 24
    add edi, eax
    add edi, 8
    add esi, 30
    lea rdx, [s_toks]
    mov ecx, 10
    mov r8d, [u_col + 8]
    call text
    call sb_reset
    SB 'PEAK '
    mov eax, [u_peak]
    call sb_dec1
    mov edi, [u_px]
    add edi, [u_pw]
    sub edi, 8 * 10
    mov esi, [u_py]
    add esi, 30
    mov r8d, [u_col + 4]
    call text_sb
    add dword [u_py], 52
    lea rsi, [u_hrate]          ; tokens/s of the last answers
    mov eax, [u_peak]
    test eax, eax
    jnz .pk
    mov eax, 10
.pk:
    mov r8d, [u_col + 52]
    mov ecx, 40
    call graph
    jc .done
    mov ecx, 18
    call room
    jc .done
    UITXT_P 'CTX'
    mov eax, [q_pos]
    imul eax, eax, 1000
    xor edx, edx
    div dword [q_ctx]
    mov r8d, [u_col + 16]
    call pmeter
    call sb_reset
    mov eax, [q_pos]
    imul eax, eax, 100
    xor edx, edx
    div dword [q_ctx]
    call sb_dec
    SB ' %'
    call pmeter_label
    call sb_reset
    SB 'TOKENS '
    mov eax, [q_pos]
    call sb_dec
    SB ' / '
    mov eax, [q_ctx]
    call sb_dec
    SB ' (fp16 KV) | TURNS '
    mov eax, [u_turns]
    call sb_dec
    mov r8d, [u_col]
    call pline
    call sb_reset
    SB 'LAST ANSWER '
    mov eax, [u_gen]
    call sb_dec
    SB ' tok | PROMPT '
    mov eax, [u_promptn]
    call sb_dec
    SB ' tok'
    mov r8d, [u_col + 8]
    call pline
    ; runtime
    lea rdx, [s_h_run]
    call phead
    call sb_reset
    SB 'HOST   x86-64 ring 0, AsmOS on UEFI'
    mov r8d, [u_col]
    call pline
    call sb_reset
    SB 'UPTIME '
    call sb_uptime
    mov r8d, [u_col]
    call pline
    call sb_reset
    SB 'MODEL  '
    mov eax, [q_ctx]
    mov ecx, LG_LAYERS
    LLM llm_get
    call sb_dec
    SB ' layers, '
    mov ecx, LG_EXPUSED
    LLM llm_get
    call sb_dec
    SB '/'
    mov ecx, LG_EXPERTS
    LLM llm_get
    call sb_dec
    SB ' experts, '
    mov ecx, LG_WTYPE
    LLM llm_get
    lea rsi, [s_wq4]
    cmp eax, 11
    jne .wq
    lea rsi, [s_wq3]
.wq:
    call sb_s
    SB ' weights'
    mov r8d, [u_col]
    call pline
    call sb_reset
    SB 'I/O    '
    mov eax, [u_sw]
    call sb_dec
    SB 'x'
    mov eax, [u_sh]
    call sb_dec
    cmp byte [q_net], 0
    jne .ionet
    SB ' GOP, USB keyboard and stick'
    jmp .iodone
.ionet:
    SB ' GOP, model from the Mac'
.iodone:
    mov r8d, [u_col]
    call pline
.done:
    pop r12
    pop rbx
    ret


; meter after a 6-character label, 14 characters of room for its text:
; EAX = 0..1000, R8D = colour
pmeter:
    push rdi
    push rsi
    push rdx
    push rcx
    mov edi, [u_px]
    add edi, 6 * 8
    mov esi, [u_py]
    add esi, 3
    mov edx, [u_pw]
    sub edx, 20 * 8
    mov ecx, 10
    cmp eax, 1000
    jbe .m
    mov eax, 1000
.m:
    call meter
    pop rcx
    pop rdx
    pop rsi
    pop rdi
    ret

pmeter_label:                   ; u_sb after the meter, then down a line
    push rdi
    push rsi
    push r8
    mov edi, [u_px]
    add edi, [u_pw]
    sub edi, 13 * 8
    mov esi, [u_py]
    mov r8d, [u_col]
    call text_sb
    add dword [u_py], 18
    pop r8
    pop rsi
    pop rdi
    ret

; A bar graph of HIST_N samples: RSI = samples, EAX = full scale,
; R8D = colour, ECX = height -> CF=1 if no room
graph:
    push rbx
    push r12
    push r13
    push r14
    push r15
    add ecx, 6
    call room
    jc .r
    sub ecx, 6
    mov r10, rsi                ; samples
    mov r12d, eax               ; scale
    test r12d, r12d
    jnz .s
    inc r12d
.s:
    mov r13d, ecx               ; height
    mov edi, [u_px]             ; frame: track colour
    mov esi, [u_py]
    mov edx, [u_pw]
    push r8
    mov r8d, [u_col + 40]
    call rect
    pop r8
    mov eax, [u_pw]             ; bar width
    xor edx, edx
    mov ecx, HIST_N
    div ecx
    mov r14d, eax
    cmp r14d, 2
    jl .done
    xor ebx, ebx
.b:
    cmp ebx, HIST_N
    jae .done
    mov eax, [r10 + rbx * 4]
    cmp eax, r12d
    jbe .h
    mov eax, r12d
.h:
    imul eax, r13d
    xor edx, edx
    div r12d
    test eax, eax
    jz .n
    mov edi, ebx
    imul edi, r14d
    add edi, [u_px]
    mov esi, [u_py]
    add esi, r13d
    sub esi, eax
    lea edx, [r14d - 1]
    mov ecx, eax
    call rect
.n:
    inc ebx
    jmp .b
.done:
    add r13d, 6
    add [u_py], r13d
    clc
.r:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---- F2: code blocks ------------------------------------------------------------------
panel_code:
    push rbx
    push r12
    cmp dword [u_cbn], 0
    jne .list
    call sb_reset
    SB 'No code yet. Code blocks from the answers'
    mov r8d, [u_col + 8]
    call pline
    call sb_reset
    SB 'appear here; Tab, arrows, Enter saves one'
    call pline
    call sb_reset
    SB 'to \code on the stick.'
    call pline
    jmp .r
.list:
    lea rdx, [s_h_blocks]
    call phead
    xor ebx, ebx                ; up to 8 entries around the selection
    mov eax, [u_cbsel]
    sub eax, 3
    jns .f
    xor eax, eax
.f:
    mov ebx, eax
    lea r12d, [ebx + 8]
.e:
    cmp ebx, r12d
    jae .prev
    cmp ebx, [u_cbn]
    jae .prev
    call sb_reset
    lea eax, [ebx + 1]
    call sb_dec
    SB '. '
    imul rcx, rbx, 16
    lea rsi, [u_cb]
    add rsi, rcx
    push rsi
    lea rsi, [rsi + 8]          ; language
    mov ecx, 8
.lg:
    lodsb
    test al, al
    jz .lgd
    call sb_c
    loop .lg
.lgd:
    pop rsi
    SB '  '
    mov eax, [rsi + 4]          ; lines
    call cb_lines
    call sb_dec
    SB ' lines'
    mov r8d, [u_col]
    cmp ebx, [u_cbsel]
    jne .ns
    mov ecx, 16                 ; selected: highlighted
    call room
    jc .prev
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
    jmp .e
.prev:                          ; the selected block itself
    lea rdx, [s_h_preview]
    call phead
    mov eax, [u_cbsel]
    imul rax, rax, 16
    lea rsi, [u_cb]
    add rsi, rax
    mov r12d, [rsi]             ; start
    mov ebx, [rsi + 4]
    add ebx, r12d               ; end
.pl:
    cmp r12d, ebx
    jae .r
    call sb_reset
    mov rsi, [u_tr]
    mov ecx, [u_pw]
    shr ecx, 3
.pc:
    cmp r12d, ebx
    jae .pd
    mov al, [rsi + r12 * 2]
    inc r12d
    cmp al, 10
    je .pd
    test ecx, ecx
    jz .pc
    call sb_c
    dec ecx
    jmp .pc
.pd:
    mov eax, K_CODE
    call kcolor
    mov r8d, eax
    mov ecx, 16
    call room
    jc .r
    call pline
    jmp .pl
.r:
    pop r12
    pop rbx
    ret

; RSI = code block -> EAX = lines in it
cb_lines:
    push rcx
    push rdx
    push rdi
    mov ecx, [rsi + 4]
    mov edx, [rsi]
    mov rdi, [u_tr]
    xor eax, eax
.l:
    test ecx, ecx
    jz .r
    cmp byte [rdi + rdx * 2], 10
    jne .n
    inc eax
.n:
    inc edx
    dec ecx
    jmp .l
.r:
    pop rdi
    pop rdx
    pop rcx
    ret

; ---- F3: system monitor ---------------------------------------------------------------
panel_sys:
    push rbx
    lea rdx, [s_h_procs]
    call phead
    xor ebx, ebx
.p:
    mov eax, [q_nworkers]
    inc eax
    cmp ebx, eax
    jae .mem
    cmp ebx, [u_nproc]
    jae .mem
    call sb_reset
    SB 'CPU'
    mov eax, ebx
    call sb_dec
    SB '  APIC '
    imul rsi, rbx, 24
    lea rax, [u_procs]
    add rsi, rax
    mov eax, [rsi]
    call sb_dec
    SB '  core '
    mov eax, [rsi + 16]
    call sb_dec
    SB ' thread '
    mov eax, [rsi + 20]
    call sb_dec
    SB '  '
    lea rsi, [w_bsp]
    test ebx, ebx
    jz .w
    lea rsi, [w_worker]
.w:
    call sb_s
    mov r8d, [u_col]
    call pline
    inc ebx
    jmp .p
.mem:
    lea rdx, [s_h_memory]
    call phead
    call sb_reset
    SB 'Total '
    mov rax, [u_ram]
    call sb_size
    SB ' | free when loaded '
    mov rax, [u_free]
    call sb_size
    mov r8d, [u_col]
    call pline
    call sb_reset
    SB 'Weights '
    mov rax, [q_total]
    call sb_size
    SB ' | KV cache + work '
    mov rax, [q_worksz]
    call sb_size
    mov r8d, [u_col]
    call pline
    call sb_reset
    SB 'KV cache: 96 KB per token, '
    mov eax, [q_ctx]
    call sb_dec
    SB ' tokens'
    mov r8d, [u_col + 8]
    call pline
    lea rdx, [s_h_fw]
    call phead
    call sb_reset
    SB 'Firmware '
    mov rax, [q_st]
    mov rsi, [rax + 24]         ; vendor, UTF-16
    mov ecx, 30
.v:
    lodsw
    test ax, ax
    jz .vd
    call sb_c
    loop .v
.vd:
    SB ' rev '
    mov rax, [q_st]
    mov eax, [rax + 32]
    shr eax, 16
    call sb_dec
    SB '.'
    mov rax, [q_st]
    movzx eax, word [rax + 32]
    call sb_dec
    mov r8d, [u_col]
    call pline
    call sb_reset
    SB 'TSC '
    mov rax, [q_hz]
    xor edx, edx
    mov ecx, 1000000
    div rcx
    call sb_dec
    SB ' MHz | screen '
    mov eax, [u_sw]
    call sb_dec
    SB 'x'
    mov eax, [u_sh]
    call sb_dec
    mov r8d, [u_col]
    call pline
    call sb_reset
    SB 'Model read at '
    mov eax, [u_load_mbs]
    call sb_dec
    SB ' MB/s from '
    mov eax, [u_nfiles]
    call sb_dec
    SB ' file(s)'
    mov r8d, [u_col]
    call pline
    lea rdx, [s_h_sens]
    call phead
    call sb_reset
    SB 'Thermal sensor '
    lea rsi, [w_yes]
    cmp byte [u_has_dts], 0
    jne .s1
    lea rsi, [w_no]
.s1:
    call sb_s
    SB ' | clock counters '
    lea rsi, [w_yes]
    cmp byte [u_has_aperf], 0
    jne .s2
    lea rsi, [w_no]
.s2:
    call sb_s
    SB ' | power '
    lea rsi, [w_yes]
    cmp byte [u_has_rapl], 0
    jne .s3
    lea rsi, [w_no]
.s3:
    call sb_s
    mov r8d, [u_col + 8]
    call pline
    pop rbx
    ret

; =============================================================================
;  Text building
; =============================================================================
sb_reset:
    mov dword [u_sblen], 0
    mov byte [u_sb], 0
    ret

sb_c:                           ; AL
    push rcx
    push rdx
    mov ecx, [u_sblen]
    cmp ecx, 250
    jae .r
    lea rdx, [u_sb]
    mov [rdx + rcx], al
    mov byte [rdx + rcx + 1], 0
    inc dword [u_sblen]
.r:
    pop rdx
    pop rcx
    ret

sb_s:                           ; RSI = zero-terminated
    push rsi
    push rax
.l:
    lodsb
    test al, al
    jz .r
    call sb_c
    jmp .l
.r:
    pop rax
    pop rsi
    ret

sb_dec:                         ; EAX unsigned
    push rax
    push rcx
    push rdx
    push rbx
    mov ebx, 10
    xor ecx, ecx
.d:
    xor edx, edx
    div ebx
    push rdx
    inc ecx
    test eax, eax
    jnz .d
.o:
    pop rax
    add al, '0'
    call sb_c
    loop .o
    pop rbx
    pop rdx
    pop rcx
    pop rax
    ret

sb_dec1:                        ; EAX = tenths -> "12.3"
    push rax
    push rcx
    push rdx
    xor edx, edx
    mov ecx, 10
    div ecx
    call sb_dec
    mov al, '.'
    call sb_c
    mov eax, edx
    call sb_dec
    pop rdx
    pop rcx
    pop rax
    ret

sb_size:                        ; RAX bytes -> "512M" / "18.6G"
    push rax
    push rcx
    push rdx
    cmp rax, 1 << 30
    jae .g
    shr rax, 20
    call sb_dec
    mov al, 'M'
    call sb_c
    jmp .r
.g:
    mov rcx, (1 << 30) / 10
    xor edx, edx
    div rcx
    call sb_dec1
    mov al, 'G'
    call sb_c
.r:
    pop rdx
    pop rcx
    pop rax
    ret

sb_2:                           ; EAX 0..99 -> two digits
    push rax
    push rcx
    push rdx
    xor edx, edx
    mov ecx, 10
    div ecx
    add al, '0'
    call sb_c
    lea eax, [edx + '0']
    call sb_c
    pop rdx
    pop rcx
    pop rax
    ret

sb_clock:                       ; the firmware clock, HH:MM:SS
    push rcx
    push rdx
    push r8
    push r9
    push r10
    push r11
    mov rax, [q_st]
    mov rax, [rax + 88]         ; runtime services
    lea rcx, [u_time]
    xor edx, edx
    mov rax, [rax + 24]         ; GetTime
    call efi
    test rax, rax
    jnz .r
    movzx eax, byte [u_time + 4]
    call sb_2
    mov al, ':'
    call sb_c
    movzx eax, byte [u_time + 5]
    call sb_2
    mov al, ':'
    call sb_c
    movzx eax, byte [u_time + 6]
    call sb_2
.r:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    pop rcx
    ret

sb_uptime:                      ; time since the dashboard started, H:MM:SS
    push rax
    push rcx
    push rdx
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [u_start]
    xor edx, edx
    div qword [q_hz]            ; seconds
    xor edx, edx
    mov ecx, 3600
    div rcx
    call sb_dec
    mov al, ':'
    call sb_c
    mov eax, edx
    xor edx, edx
    mov ecx, 60
    div ecx
    call sb_2
    mov al, ':'
    call sb_c
    mov eax, edx
    call sb_2
    pop rdx
    pop rcx
    pop rax
    ret

; EAX = tokens, RCX = ticks -> EAX = tokens/s * 10
rate10:
    test rcx, rcx
    jz .z
    push rdx
    mov eax, eax
    imul rax, [q_hz]
    imul rax, rax, 10
    xor edx, edx
    div rcx
    pop rdx
    ret
.z:
    xor eax, eax
    ret

; =============================================================================
;  Memory for the conversation
; =============================================================================
ui_alloc:
    mov rcx, TR_MAX * 2
    call alloc_pages
    mov [u_tr], rax
    test rax, rax
    jz .no
    mov rcx, LN_MAX * 4
    call alloc_pages
    mov [u_ln], rax
    test rax, rax
    jz .no
    mov rcx, TR_MAX + 0x10000   ; saving, and the memory map
    call alloc_pages
    mov [u_save], rax
    test rax, rax
    jz .no
    mov dword [u_lnn], 1
    mov rax, [u_ln]
    mov dword [rax], 0
    mov dword [u_wrap], 80
    clc
    ret
.no:
    stc
    ret

ui_free:
    mov rax, [u_tr]
    mov rcx, TR_MAX * 2
    call free_pages
    mov rax, [u_ln]
    mov rcx, LN_MAX * 4
    call free_pages
    mov rax, [u_save]
    mov rcx, TR_MAX + 0x10000
    call free_pages
    ret

; Processor details for the System panel (before the workers start)
proc_info:
    push rbx
    cmp qword [q_mp], 0
    je .r
    xor ebx, ebx
.l:
    cmp ebx, [q_nthreads]
    jae .r
    cmp ebx, 64
    jae .r
    mov rcx, [q_mp]
    mov edx, ebx
    imul r8, rbx, 24
    lea rax, [u_procs]
    add r8, rax
    mov rax, [rcx + 8]          ; GetProcessorInfo
    call efi
    test rax, rax
    jnz .r
    inc ebx
    mov [u_nproc], ebx
    jmp .l
.r:
    pop rbx
    ret

; =============================================================================
;  Data
; =============================================================================
align 8
u_tr        dq 0
u_ln        dq 0
u_save      dq 0
u_start     dq 0
u_sample_t  dq 0
u_sens_t    dq 0
u_busy      dq 0
u_mperf     dq 0
u_aperf     dq 0
u_ram       dq 0
u_free      dq 0
u_dsize     dq 0
u_dver      dq 0
u_th_list   dq 0
u_lang      dq 0
u_time      times 16 db 0
u_trlen     dd 0
u_lnn       dd 1
u_wrap      dd 80
u_rows      dd 10
u_scroll    dd 0
u_inlen     dd 0
u_state     dd 0
u_npend     dd 0
u_ipend     dd 0
u_gen       dd 0
u_promptn   dd 0
u_turns     dd 0
u_last_rate dd 0
u_peak      dd 0
u_net_n     dd 0
u_net_off   db 0
u_panel     dd 0
u_focus     dd 0
u_th_n      dd 0
u_th_cur    dd -1
u_th_sub    dd 0
u_cbn       dd 0
u_cbsel     dd 0
u_caplen    dd 0
u_utf       dd 0
u_cp        dd 0
u_bt        dd 0
u_langlen   dd 0
u_sblen     dd 0
u_sw        dd 0
u_sh        dd 0
u_px        dd 0
u_py        dd 0
u_pw        dd 0
u_pbot      dd 0
u_top_right dd 0
u_tc_open   dd -1
u_tc_close  dd -1
u_model     dd 0
u_tjmax     dd 100
u_temp      dd 0
u_mhz       dd 0
u_watts10   dd 0
u_energy    dd 0
u_eunit     dd 0
u_nproc     dd 0
u_load_mbs  dd 0
u_lx        dd 0
u_nfiles    dd 0
align 8
u_notice_t  dq 0
u_notice    times 72 db 0
u_quit      db 0
u_full      db 0
u_top_dirty db 0
u_chat_dirty db 0
u_chat_part db 0
align 4
u_dtop dd 0
u_dlnn dd 0
u_ty dd 0
u_th dd 0
u_panel_dirty db 0
u_tools     db 1
u_warm      db 0
u_bootui    db 0
u_booted    db 0
u_bl_k      db 0
align 8
u_bl_t      dq 0
u_bl_fan    dq 0
u_load_done dq 0
u_bl_n      dd 0
u_bl_x      dd 0
u_load_pm   dd -1
u_bwin      times 48 db 0
u_bl_kind   times BL_LINES db 0
u_bl        times BL_LINES * BL_W db 0
u_sysok     db 0
u_kvsave    db 0
align 4
u_sysq      dd 0
u_sysn      dd 0
u_kvhdr     times 16 db 0
u_stop      db 0
u_stopped   db 0
u_cap       db 0
u_incode    db 0
u_langst    db 0
u_toolrounds db 0
u_has_dts   db 0
u_has_ptm   db 0
u_has_aperf db 0
u_has_rapl  db 0
align 4
u_chat      times 48 db 0       ; windows: see API_UI_FRAME
u_pan       times 48 db 0
u_col       times 16 dd 0       ; the look's colours
u_hutil     times HIST_N dd 0
u_hrate     times HIST_N dd 0
u_cb        times CB_MAX * 16 db 0
u_procs     times 64 * 24 db 0
u_sb        times 256 db 0
u_run       times 256 db 0
u_brand     times 52 db 0
u_thname    times 64 db 0
u_toolname  times 32 db 0
u_toolarg   times 128 db 0
u_toolres   times 1024 db 0
u_capbuf    times CAP_MAX db 0
u_cfg       times 1024 db 0
u_fname     times 64 dw 0

; K_* -> index into u_col
kmap        db 0, 1, 4, 3, 2, 4, 0xFF, 0  ; text, highlight, mark, program, dim, mark, red, text

state_names:
    dd s_st_idle - state_names, s_st_read - state_names
    dd s_st_gen - state_names, s_st_idle - state_names
s_st_idle   db 'READY', 0
s_st_read   db 'READING', 0
s_st_gen    db 'ANSWERING', 0
s_st_warm   db 'WARMING UP', 0

tab_names:
    dd t_hud - tab_names, t_code - tab_names, t_sys - tab_names, t_th - tab_names
t_hud       db 'F1:HUD', 0
t_code      db 'F2:CODE', 0
t_sys       db 'F3:SYSMON', 0
t_th        db 'F4:HARDWARE', 0

panel_titles:
    dd pt_hud - panel_titles, pt_code - panel_titles
    dd pt_sys - panel_titles, pt_th - panel_titles
pt_hud      db 'HUD :: CPU, memory, speed', 0
pt_code     db 'Code blocks', 0
pt_sys      db 'System monitor', 0
pt_th       db 'Hardware :: temperatures and fans', 0

s_chat_title db 'Chat :: Qwen3-Coder-30B-A3B', 0
s_focus_chat db 'FOCUS:CHAT', 0
s_focus_panel db 'FOCUS:PANEL', 0
s_keys      db 'Tab focus  F1-F4 panels  PgUp/PgDn scroll  Esc stop/quit', 0
s_cmds      db '/reset /clear /tools /theme /fan /save /help /exit'
s_cmds_len  equ $ - s_cmds
            db 0
s_toks      db 'tok/s', 0
s_h_cpu     db 'CPU', 0
s_h_util    db 'COMPUTE USE', 0
s_h_mem     db 'MEMORY', 0
s_h_inf     db 'INFERENCE & CONTEXT', 0
s_h_run     db 'RUNTIME', 0
s_h_blocks  db 'BLOCKS', 0
s_h_preview db 'SELECTED', 0
s_h_procs   db 'PROCESSORS', 0
s_h_memory  db 'MEMORY', 0
s_h_fw      db 'FIRMWARE AND DEVICES', 0
s_h_sens    db 'SENSORS', 0
s_you       db 'You> ', 0
s_qwen      db 'Qwen> ', 0
s_stopped   db '(stopped) ', 0
s_ctx_full  db 'The context is full: /reset to start again.', 0
s_busy      db 'Busy answering: Esc stops it first.', 0
s_reset_done db '(conversation forgotten)', 0
s_tools_reset db '(conversation restarted)', 0
s_tools_on  db 'Tools are on: the model can list and set themes and read the system status.', 0
s_tools_off db 'Tools are off.', 0
s_effort    db 'Qwen3-Coder has no reasoning mode: it always answers directly.', 0
s_saved_chat db 'Conversation saved to \chat.txt', 0
s_save_fail db 'Could not write to the stick.', 0
s_help      db '/reset forget all  /clear clear the screen  /tools on|off  /theme [NAME]  /fan curve|max|auto|20-100  /save  /exit.  F1-F4 panels (F4: fans), Tab moves the keys to the panel (arrows, Enter, Left/Right), PgUp/PgDn scroll, Esc stops an answer, or (when idle) quits to the file manager.', 0
s_welcome1  db 'AsmOS + Qwen3-Coder-30B-A3B, running on the CPU in ring 0.', 0
s_welcome2  db 'Type a message and press Enter. Code blocks collect in F2, fans are in F4, /theme lists the looks.', 0
s_welcome3  db 'Tools are on: try "list the themes" or "switch to a dark theme". (/tools off to skip them.)', 0
s_tool_unknown db 'Error: unknown function', 0
s_th_list   db 'Themes: default (AsmOS)', 0
s_th_inuse  db '. In use: ', 0
s_tr_open   db '<|im_start|>user', 10, '<tool_response>', 10, 0
s_tr_close  db 10, '</tool_response><|im_end|>', 10, '<|im_start|>assistant', 10, 0
s_fn_tag    db '<function=', 0
s_par_tag   db '<parameter=', 0
t_set_theme db 'set_theme', 0
t_list_themes db 'list_themes', 0
t_status    db 'system_status', 0
s_tc_open   db '<tool_call>', 0
s_tc_close  db '</tool_call>', 0
c_clear     db '/clear', 0
c_tools     db '/tools', 0
c_theme     db '/theme', 0
c_save      db '/save', 0
c_fan       db '/fan', 0
c_effort    db '/effort', 0
w_on        db 'on', 0
w_off       db 'off', 0
w_on_u      db 'ON', 0
w_off_u     db 'OFF', 0
w_greedy_u  db 'GREEDY', 0
w_sample_u  db 'T0.7', 0
w_dflt   db 'default', 0
s_boot_title db 'AsmOS :: starting Qwen3-Coder', 0
s_wq3 db 'Q3_K', 0
s_wq4 db 'Q4_K/Q6_K', 0
s_th_asis db "AsmOS's current look", 0
w_asmos     db 'asmos', 0
w_mwait     db 'idle cores sleep (MWAIT)', 0
w_spin      db 'idle cores spin', 0
w_bsp       db 'boot CPU, runs the chat too', 0
w_worker    db 'engine worker', 0
w_yes       db 'yes', 0
w_no        db 'no', 0
w_txt       db 'txt', 0
w_cfg       dw __utf16__('\qwen.cfg'), 0
w_kvfile    dw __utf16__('\qwen.kv'), 0
s_kv_saving db 'Saving the warm-up to \qwen.kv, so the next start is quick...', 0
s_kv_saved  db 'Warm-up saved to \qwen.kv: next time it loads in a moment.', 0
s_kv_fail   db 'Could not save \qwen.kv (stick full or read-only?).', 0
w_chatfile  dw __utf16__('\chat.txt'), 0
w_codedir   dw __utf16__('\code'), 0
w_codeblk   dw __utf16__('\code\block'), 0
lang_tab    db 'c', 0, 'c', 0, 'cpp', 0, 'cpp', 0, 'c++', 0, 'cpp', 0
            db 'python', 0, 'py', 0, 'py', 0, 'py', 0, 'asm', 0, 'asm', 0
            db 'nasm', 0, 'asm', 0, 'x86asm', 0, 'asm', 0
            db 'javascri', 0, 'js', 0, 'js', 0, 'js', 0, 'typescri', 0, 'ts', 0
            db 'bash', 0, 'sh', 0, 'sh', 0, 'sh', 0, 'shell', 0, 'sh', 0
            db 'rust', 0, 'rs', 0, 'go', 0, 'go', 0, 'java', 0, 'java', 0
            db 'html', 0, 'html', 0, 'css', 0, 'css', 0, 'json', 0, 'json', 0
            db 'makefile', 0, 'mk', 0, 0
; Intel family-6 models with the package energy counter (Sandy Bridge on)
rapl_models db 0x2A, 0x2D, 0x3A, 0x3C, 0x3E, 0x3F, 0x45, 0x46, 0x47, 0x4E
            db 0x4F, 0x55, 0x56, 0x5E, 0x66, 0x6A, 0x6C, 0x7D, 0x7E, 0x8C
            db 0x8D, 0x8E, 0x8F, 0x97, 0x9A, 0x9E, 0xA5, 0xA6, 0xA7, 0xAA
            db 0xAC, 0xB7, 0xBA, 0xBF, 0xC5, 0xC6, 0
s_sys_tools:
    db '<|im_start|>system', 10
    db 'You are Qwen, a coding assistant running on AsmOS, a small operating system '
    db 'written in x86-64 assembly that boots from a USB stick. You run on the '
    db "computer's CPU, in ring 0, with no other operating system.", 10, 10
    db 'You have access to the following functions:', 10, 10, '<tools>', 10
    db '<function>', 10, '<name>list_themes</name>', 10
    db '<description>List the Kaleidoscope themes (Mac OS 7-9 desktop schemes) on the '
    db 'USB stick, and the one in use</description>', 10
    db '<parameters>', 10, '</parameters>', 10, '</function>', 10
    db '<function>', 10, '<name>set_theme</name>', 10
    db '<description>Change the look of the AsmOS desktop and this chat to a theme '
    db 'from list_themes</description>', 10
    db '<parameters>', 10, '<parameter>', 10, '<name>name</name>', 10
    db '<type>string</type>', 10
    db '<description>A theme name from list_themes, or default for AsmOS', 39, 's own '
    db 'look</description>', 10, '</parameter>', 10, '<required>[`name`]</required>', 10
    db '</parameters>', 10, '</function>', 10
    db '<function>', 10, '<name>system_status</name>', 10
    db '<description>The CPU, its temperature, clock and power, memory use, generation '
    db 'speed and context use of this computer</description>', 10
    db '<parameters>', 10, '</parameters>', 10, '</function>', 10
    db '</tools>', 10, 10
    db 'If you choose to call a function ONLY reply in the following format with NO '
    db 'suffix:', 10, 10
    db '<tool_call>', 10, '<function=example_function_name>', 10
    db '<parameter=example_parameter_1>', 10, 'value_1', 10, '</parameter>', 10
    db '</function>', 10, '</tool_call>', 10, 10
    db '<IMPORTANT>', 10, 'Reminder:', 10
    db '- Function calls MUST follow the specified format: an inner '
    db '<function=...></function> block must be nested within <tool_call></tool_call> '
    db 'XML tags', 10
    db '- Required parameters MUST be specified', 10
    db '- You may provide optional reasoning for your function call in natural '
    db 'language BEFORE the function call, but NOT after', 10
    db '- If there is no function call available, answer the question like normal '
    db 'with your current knowledge and do not tell the user about function calls', 10
    db '</IMPORTANT><|im_end|>', 10, 0
