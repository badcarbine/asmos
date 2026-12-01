; =============================================================================
;  wifi.asm - Qualcomm Atheros AR9462 wireless adapter driver for AsmOS
;
;  Stage 1: detect and identify.
;      run wifi.bin
;  Finds the card on the PCI bus, enables access to its registers, reads the
;  chip revision, wakes the chip with the same power-on sequence the Linux
;  ath9k driver uses, and reads the MAC address from the card's calibration
;  data (OTP or EEPROM). Nothing is transmitted.
;
;  Register addresses and sequences follow the Linux ath9k driver
;  (drivers/net/wireless/ath/ath9k), Copyright (c) 2008-2011 Atheros
;  Communications Inc., ISC licence:
;
;  Permission to use, copy, modify, and/or distribute this software for any
;  purpose with or without fee is hereby granted, provided that the above
;  copyright notice and this permission notice appear in all copies.
;
;  THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
;  WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
;  MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
;  ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
;  WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
;  ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
;  OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
; =============================================================================
%include "asmos.inc"

%ifdef TEST_E1000                ; test builds only: use QEMU's Intel e1000
ATH_VENDOR      equ 0x8086          ; to exercise the PCI and register code
AR9462_DEVICE   equ 0x100E
%else
ATH_VENDOR      equ 0x168C
AR9462_DEVICE   equ 0x0034
%endif

; registers (offsets into BAR0)
AR_RC           equ 0x4000
AR_RC_HOSTIF    equ 0x00000100
AR_WA           equ 0x4004
AR_WA_D3_L1_DISABLE            equ 1 << 14
AR_WA_ASPM_TIMER_BASED_DISABLE equ 1 << 17
AR_SREV         equ 0x4020
AR_INTR_SYNC_CAUSE  equ 0x4028
AR_INTR_SYNC_ENABLE equ 0x402C
AR_INTR_SYNC_TIMEOUTS equ 0x00003000  ; LOCAL_TIMEOUT | RADM_CPL_TIMEOUT
AR_EEPROM_STATUS_DATA equ 0x4084
AR_EEPROM_BUSY  equ 0x00050000        ; DATA_BUSY | DATA_PROT_ACCESS
AR5416_EEPROM_OFFSET equ 0x2000
AR_RTC_RC       equ 0x7000
AR_RTC_RC_MAC_WARM equ 1
AR_RTC_RESET    equ 0x7040
AR_RTC_STATUS   equ 0x7044
AR_RTC_STATUS_M equ 0x0F
RTC_SHUTDOWN    equ 1
RTC_ON          equ 2
AR_RTC_FORCE_WAKE equ 0x704C
AR_STA_ID1      equ 0x8004
AR_STA_ID1_PWR_SAV equ 0x00040000
AR_PHY_CHIP_ID  equ 0x9818
AR9300_OTP_BASE equ 0x14000
AR9300_OTP_STATUS equ 0x15F18
AR9300_OTP_READ_DATA equ 0x15F1C

AR_SREV_VERSION_9462 equ 0x280

    lea rsi, [s_title]
    call ptitle

    ; ---- 1. find the card ----
    call find_card
    jnc .found
    lea rsi, [s_no_card]
    call pbad
    mov eax, 1
    ret
.found:
    lea rsi, [s_found]
    call ps
    mov eax, [pci_addr]
    call p_bdf
    lea rsi, [s_ids]
    call ps
    call pnl

    ; ---- 2. PCI setup: memory BAR, power state, memory decoding ----
    mov edx, 0x10
    call cfg_rd
    mov r12d, eax
    test eax, 1
    jnz .bar_io
    and eax, 0xFFFFFFF0
    mov r13, rax
    mov eax, r12d
    shr eax, 1
    and eax, 3
    cmp eax, 2
    jne .bar32
    mov edx, 0x14
    call cfg_rd
    shl rax, 32
    or r13, rax
.bar32:
    test r13, r13
    jz .bar_none
    mov [bar0], r13
    lea rsi, [s_bar]
    call ps
    mov rax, r13
    mov ecx, 8
    mov rdx, rax                ; above 4 GB: show all 16 digits
    shr rdx, 32
    jz .bar_digits
    mov ecx, 16
.bar_digits:
    call phex0x
    call pnl

    call power_d0               ; PCI power management: D3 -> D0
    mov edx, 0x04               ; enable memory decoding
    call cfg_rd
    mov r12d, eax
    lea rsi, [s_cmd]
    call ps
    movzx eax, r12w
    mov ecx, 4
    call phex0x
    test r12d, 2
    jz .enable
    lea rsi, [s_mem_on]
    call ps
    call pnl
    jmp .regs
.enable:
    movzx eax, r12w             ; write only the command half: the status
    or eax, 2                   ; half has write-1-to-clear bits
    mov edx, 0x04
    call cfg_wr
    lea rsi, [s_mem_enabled]
    call ps
    call pnl

    ; ---- 3. chip revision (readable before waking, as in ath9k) ----
.regs:
    mov edx, AR_SREV
    call rd
    mov [srev], eax
    lea rsi, [s_srev]
    call ps
    mov eax, [srev]
    mov ecx, 8
    call phex0x
    call pnl
    mov eax, [srev]
    cmp eax, 0xFFFFFFFF
    je .no_regs
    cmp eax, 0xDEADBEEF
    je .no_regs
    lea rsi, [s_chip]
    call ps
    mov eax, [srev]
    cmp al, 0xFF
    jne .old_format
    mov ecx, eax
    and ecx, 0xFFFC0000         ; macVersion = (srev & VERSION2) >> TYPE2_S
    shr ecx, 12
    mov [mac_version], ecx
    shr eax, 8
    and eax, 0x0F
    mov [mac_rev], eax
    cmp ecx, AR_SREV_VERSION_9462
    jne .other_chip
    lea rsi, [s_ar9462]
    call ps
    mov eax, [mac_rev]
    lea rsi, [s_rev20]
    cmp eax, 2
    je .rev_name
    lea rsi, [s_rev21]
    cmp eax, 3
    je .rev_name
    lea rsi, [s_rev_unknown]
.rev_name:
    call ps
    call pnl
    jmp .rtc
.other_chip:
    lea rsi, [s_version]
    call ps
    mov eax, [mac_version]
    mov ecx, 3
    call phex0x
    lea rsi, [s_revision]
    call ps
    mov eax, [mac_rev]
    call pdec
    lea rsi, [s_not_9462]
    call pwarn
    jmp .rtc
.old_format:
    lea rsi, [s_old_srev]
    call pwarn

    ; ---- 4. power state and wake-up ----
.rtc:
    lea rsi, [s_rtc_before]
    call ps
    call p_rtc
    call pnl
    lea rsi, [s_waking]
    call ps
    call chip_wake
    jc .wake_failed
    lea rsi, [s_ok]
    call pgood
    lea rsi, [s_rtc_after]
    call ps
    call p_rtc
    call pnl
    mov edx, AR_PHY_CHIP_ID
    call rd
    push rax
    lea rsi, [s_phy_id]
    call ps
    pop rax
    mov ecx, 8
    call phex0x
    call pnl

    ; ---- 5. calibration data and MAC address ----
    call read_caldata
    xor eax, eax
    lea rsi, [s_done]
    call pgood
    lea rsi, [s_photo]
    call ps
    xor eax, eax
    ret

.wake_failed:
    lea rsi, [s_failed]
    call pbad
    lea rsi, [s_rtc_after]
    call ps
    call p_rtc
    call pnl
    lea rsi, [s_photo]
    call ps
    mov eax, 2
    ret
.no_regs:
    lea rsi, [s_no_regs]
    call pbad
    lea rsi, [s_photo]
    call ps
    mov eax, 3
    ret
.bar_io:
.bar_none:
    lea rsi, [s_no_bar]
    call pbad
    mov eax, 4
    ret

; =============================================================================
;  PCI configuration space
; =============================================================================
cfg_addr:                       ; EAX = bus/dev/fn | offset -> port 0xCF8
    and eax, 0x00FFFFFC
    or eax, 0x80000000
    push rdx
    mov dx, 0xCF8
    out dx, eax
    pop rdx
    ret

pci_rd:                         ; EAX = address -> EAX = dword
    push rdx
    pushfq
    cli
    call cfg_addr
    mov dx, 0xCFC
    in eax, dx
    popfq
    pop rdx
    ret

cfg_rd:                         ; EDX = offset in the card's config space
    mov eax, [pci_addr]
    or eax, edx
    jmp pci_rd

cfg_wr:                         ; EDX = offset, EAX = value
    push rax
    push rdx
    pushfq
    cli
    push rax
    mov eax, [pci_addr]
    or eax, edx
    call cfg_addr
    pop rax
    mov dx, 0xCFC
    out dx, eax
    popfq
    pop rdx
    pop rax
    ret

; Scan every bus/device/function for vendor 168C, device 0034. CF if absent.
find_card:
    xor ebx, ebx
.l:
    mov eax, ebx
    shl eax, 8                  ; bus/device/function in bits 23..8
    call pci_rd
    cmp eax, (AR9462_DEVICE << 16) | ATH_VENDOR
    je .found
    inc ebx
    cmp ebx, 0x10000
    jb .l
    stc
    ret
.found:
    mov eax, ebx
    shl eax, 8
    mov [pci_addr], eax
    clc
    ret

; If the card is in a low-power PCI state (D1-D3), move it to D0.
power_d0:
    mov edx, 0x04
    call cfg_rd
    test eax, 0x00100000        ; status: capability list present?
    jz .done
    mov edx, 0x34
    call cfg_rd
    movzx ecx, al
.cap:
    and ecx, 0xFC
    jz .done
    mov edx, ecx
    call cfg_rd
    cmp al, 1                   ; power management capability
    je .pm
    movzx ecx, ah
    jmp .cap
.pm:
    lea edx, [ecx + 4]          ; PMCSR
    call cfg_rd
    mov r8d, eax
    lea rsi, [s_power]
    call ps
    mov eax, r8d
    and eax, 3
    call pdec
    test r8d, 3
    jz .already
    mov eax, r8d                ; set D0 and wait the 10 ms PCI requires
    and eax, 0xFFFFFFFC
    lea edx, [ecx + 4]
    call cfg_wr
    mov rdi, 10
    api SLEEP
    lea rsi, [s_now_d0]
    call ps
.already:
    call pnl
.done:
    ret

; =============================================================================
;  Registers (memory-mapped through BAR0)
; =============================================================================
rd:                             ; EDX = register -> EAX
    push rbx
    mov rbx, [bar0]
    mov eax, [rbx + rdx]
    pop rbx
    ret

wr:                             ; EDX = register, EAX = value
    push rbx
    mov rbx, [bar0]
    mov [rbx + rdx], eax
    mov ebx, [rbx + AR_SREV]    ; read back: flush posted PCIe writes
    pop rbx
    ret

set_bits:                       ; EDX = register, EAX = bits
    push rcx
    mov ecx, eax
    call rd
    or eax, ecx
    call wr
    pop rcx
    ret

clr_bits:
    push rcx
    mov ecx, eax
    call rd
    not ecx
    and eax, ecx
    call wr
    pop rcx
    ret

delay_ms:                       ; RDI = milliseconds
    api SLEEP
    ret

; Wait until (register EDX & ECX) == R8D, up to R9D milliseconds. CF on timeout.
wait_reg:
    push rax
.l:
    call rd
    and eax, ecx
    cmp eax, r8d
    je .ok
    test r9d, r9d
    jz .timeout
    dec r9d
    push rdi
    mov rdi, 1
    api SLEEP
    pop rdi
    jmp .l
.ok:
    pop rax
    clc
    ret
.timeout:
    pop rax
    stc
    ret

; =============================================================================
;  Chip power-up (ath9k: __ath9k_hw_init -> set_reset_power_on ->
;  set_reset(WARM) -> set_power_awake)
; =============================================================================
chip_wake:
    mov edx, AR_WA              ; permanent copy of AR_WA with bits 14, 17
    call rd
    or eax, AR_WA_D3_L1_DISABLE | AR_WA_ASPM_TIMER_BASED_DISABLE
    mov [wa_val], eax

    ; power-on reset
    call write_wa
    mov edx, AR_RTC_FORCE_WAKE
    mov eax, 3                  ; FORCE_WAKE_EN | FORCE_WAKE_ON_INT
    call wr
    mov edx, AR_RTC_RESET
    xor eax, eax
    call wr
    mov rdi, 1
    call delay_ms
    mov edx, AR_RTC_RESET
    mov eax, 1
    call wr
    mov edx, AR_RTC_STATUS
    mov ecx, AR_RTC_STATUS_M
    mov r8d, RTC_ON
    mov r9d, 100
    call wait_reg
    jc .fail

    ; warm MAC reset
    call write_wa
    mov edx, AR_RTC_FORCE_WAKE
    mov eax, 3
    call wr
    mov edx, AR_INTR_SYNC_CAUSE
    call rd
    test eax, AR_INTR_SYNC_TIMEOUTS
    jz .no_timeout
    mov edx, AR_INTR_SYNC_ENABLE
    xor eax, eax
    call wr
    mov edx, AR_RC
    mov eax, AR_RC_HOSTIF
    call wr
.no_timeout:
    mov edx, AR_RTC_RC
    mov eax, AR_RTC_RC_MAC_WARM
    call wr
    mov rdi, 1
    call delay_ms
    mov edx, AR_RTC_RC
    xor eax, eax
    call wr
    mov edx, AR_RTC_RC
    mov ecx, 3
    xor r8d, r8d
    mov r9d, 100
    call wait_reg
    jc .fail
    mov edx, AR_RC
    xor eax, eax
    call wr

    ; set_power_awake
    call write_wa
    mov edx, AR_RTC_FORCE_WAKE
    mov eax, 1
    call set_bits
    mov ecx, 10
.poll:
    mov edx, AR_RTC_STATUS
    call rd
    and eax, AR_RTC_STATUS_M
    cmp eax, RTC_ON
    je .awake
    mov rdi, 1
    call delay_ms
    mov edx, AR_RTC_FORCE_WAKE
    mov eax, 1
    call set_bits
    dec ecx
    jnz .poll
    jmp .fail
.awake:
    mov edx, AR_STA_ID1
    mov eax, AR_STA_ID1_PWR_SAV
    call clr_bits
    clc
    ret
.fail:
    stc
    ret

write_wa:
    mov edx, AR_WA
    mov eax, [wa_val]
    call wr
    mov rdi, 1
    jmp delay_ms

p_rtc:                          ; print the RTC power state
    mov edx, AR_RTC_STATUS
    call rd
    and eax, AR_RTC_STATUS_M
    push rax
    lea rsi, [s_rtc_shutdown]
    cmp eax, 1
    je .p
    lea rsi, [s_rtc_on]
    cmp eax, 2
    je .p
    lea rsi, [s_rtc_sleep]
    cmp eax, 4
    je .p
    lea rsi, [s_rtc_wakeup]
    cmp eax, 8
    je .p
    lea rsi, [s_rtc_other]
.p:
    call ps
    pop rax
    lea rsi, [s_open_paren]
    call ps
    mov ecx, 1
    call phex0x
    mov rdi, ')'
    api PUTC
    ret

; =============================================================================
;  Calibration data (ath9k: ar9300_eeprom_restore_internal)
;
;  Stored backwards from a base address, as blocks: a 4-byte header (code,
;  reference, length, version), the data, and a 16-bit checksum. Block data
;  are (offset, length, bytes...) patches applied to the calibration
;  structure, whose bytes 2..7 are the MAC address.
; =============================================================================
read_caldata:
    lea rdi, [caldata]          ; start from zeros (ath9k starts from a
    xor eax, eax                ; template; we only need the MAC address)
    mov ecx, CAL_SIZE
    rep stosb
    lea r12, [sources]
.source:
    movzx eax, byte [r12]
    cmp eax, 0xFF
    je .none
    mov [src_kind], al
    mov eax, [r12 + 1]
    mov [cptr], eax
    mov dword [cached_word], -1
    mov eax, [cptr]             ; valid if the 4 header bytes are not all
    mov ecx, 4                  ; zero or all ones
    lea rdi, [hdr]
    call read_bytes
    jc .next_source
    mov eax, [hdr]
    test eax, eax
    jz .next_source
    cmp eax, -1
    jne .found
.next_source:
    add r12, 5
    jmp .source
.none:
    lea rsi, [s_no_cal]
    call pwarn
    ret
.found:
    lea rsi, [s_cal_found]
    call ps
    lea rsi, [s_eeprom]
    cmp byte [src_kind], 0
    je .kind
    lea rsi, [s_otp]
.kind:
    call ps
    lea rsi, [s_at]
    call ps
    mov eax, [cptr]
    mov ecx, 3
    call phex0x
    call pnl
    call raw_dump               ; diagnostics: the first 32 bytes
    mov dword [blocks], 0
    mov dword [patched], 0
    xor r13d, r13d              ; iterations (ath9k: at most 100)
.block:
    cmp r13d, 100
    jae .summary
    inc r13d
    mov eax, [cptr]
    mov ecx, 4
    lea rdi, [hdr]
    call read_bytes
    jc .summary
    mov eax, [hdr]
    test eax, eax
    jz .summary
    cmp eax, -1
    je .summary
    movzx eax, byte [hdr]       ; unpack the header
    shr eax, 5
    and eax, 7
    mov [code], eax
    movzx eax, byte [hdr + 1]
    shl eax, 4
    and eax, 0x7F0
    movzx ecx, byte [hdr + 2]
    shr ecx, 4
    or eax, ecx
    mov [length], eax
    call block_line             ; diagnostics: show the header
    mov eax, [length]
    cmp eax, 1024
    jae .bad_header
    cmp eax, [cptr]
    ja .bad_header
    mov eax, [cptr]             ; header + data + checksum
    mov ecx, [length]
    add ecx, 6
    lea rdi, [block]
    call read_bytes
    jc .summary
    xor eax, eax                ; checksum: 16-bit sum of the data bytes
    xor ecx, ecx
    lea rsi, [block + 4]
.sum:
    cmp ecx, [length]
    jae .summed
    movzx edx, byte [rsi + rcx]
    add eax, edx
    inc ecx
    jmp .sum
.summed:
    and eax, 0xFFFF
    mov ecx, [length]
    lea rsi, [block + 4]        ; (label + register needs LEA first in
    movzx edx, word [rsi + rcx] ;  position-independent code)
    call sum_line               ; diagnostics: both checksums
    cmp eax, edx
    jne .skip_block
    inc dword [blocks]
    cmp dword [code], 0         ; uncompressed: the whole structure
    je .plain
    cmp dword [code], 3         ; block patches
    jne .skip_block
    call apply_patches
    jmp .skip_block
.plain:
    mov ecx, [length]
    cmp ecx, CAL_SIZE
    jbe .plain_copy
    mov ecx, CAL_SIZE
.plain_copy:
    lea rsi, [block + 4]
    lea rdi, [caldata]
    rep movsb
    mov dword [patched], 1
.skip_block:
    mov eax, [length]
    add eax, 6
    sub [cptr], eax
    js .summary
    jmp .block
.bad_header:
    cmp dword [shown], 12
    ja .bad_quiet
    lea rsi, [s_bad_len]
    call ps
    call pnl
.bad_quiet:
    sub dword [cptr], 4
    js .summary
    jmp .block
.summary:
    lea rsi, [s_blocks]
    call ps
    mov eax, [blocks]
    call pdec
    call pnl
    lea rsi, [s_mac]
    call ps
    mov eax, [caldata + 2]
    or ax, [caldata + 6]
    test eax, eax
    jz .no_mac
    lea rbx, [caldata + 2]
    xor r13d, r13d
.mac:
    movzx eax, byte [rbx + r13]
    mov ecx, 2
    call phex
    inc r13d
    cmp r13d, 6
    je .mac_done
    mov rdi, ':'
    api PUTC
    jmp .mac
.mac_done:
    call pnl
    ret
.no_mac:
    lea rsi, [s_no_mac]
    call ps
    call pnl
    ret

; ---- diagnostics ----
raw_dump:                       ; 32 bytes from cptr downwards
    lea rsi, [s_raw]
    call ps
    mov eax, [cptr]
    mov ecx, 32
    lea rdi, [block]
    call read_bytes
    jc .err
    xor ebx, ebx
    lea r8, [block]
.l:
    movzx eax, byte [r8 + rbx]
    mov ecx, 2
    call phex
    mov rdi, ' '
    api PUTC
    inc ebx
    cmp ebx, 16
    jne .not_mid
    call pnl
    lea rsi, [s_raw_indent]
    call ps
.not_mid:
    cmp ebx, 32
    jb .l
    jmp pnl
.err:
    lea rsi, [s_read_err]
    call ps
    jmp pnl

block_line:                     ; "  Block at 0x3FF: header .. .. .. .., code, ref, length"
    inc dword [shown]
    cmp dword [shown], 12       ; keep the screen readable
    ja .ret
    lea rsi, [s_block_at]
    call ps
    mov eax, [cptr]
    mov ecx, 3
    call phex0x
    lea rsi, [s_header]
    call ps
    xor ebx, ebx
    lea r8, [hdr]
.h:
    movzx eax, byte [r8 + rbx]
    mov ecx, 2
    call phex
    mov rdi, ' '
    api PUTC
    inc ebx
    cmp ebx, 4
    jb .h
    lea rsi, [s_code]
    call ps
    mov eax, [code]
    call pdec
    lea rsi, [s_ref]
    call ps
    movzx eax, byte [hdr]       ; reference = (b0 & 0x1F) | ((b1 >> 2) & 0x20)
    and eax, 0x1F
    movzx ecx, byte [hdr + 1]
    shr ecx, 2
    and ecx, 0x20
    or eax, ecx
    call pdec
    lea rsi, [s_len]
    call ps
    mov eax, [length]
    call pdec
.ret:
    ret

sum_line:                       ; EAX = computed, EDX = stored checksum
    cmp dword [shown], 12
    ja .ret
    push rax
    lea rsi, [s_sum]
    call ps
    mov ecx, 4
    call phex0x
    lea rsi, [s_stored]
    call ps
    mov eax, edx
    call phex0x
    pop rax
    lea rsi, [s_sum_ok]
    cmp eax, edx
    je .p
    lea rsi, [s_sum_bad]
.p:
    call ps
    call pnl
.ret:
    ret

apply_patches:                  ; block data: (offset, length, bytes) ...
    xor ecx, ecx                ; position in the block
    xor edx, edx                ; spot in the structure
.l:
    cmp ecx, [length]
    jae .done
    lea rsi, [block + 4]
    movzx eax, byte [rsi + rcx]
    add edx, eax
    movzx eax, byte [rsi + rcx + 1]
    test eax, eax
    jz .next
    lea r8d, [edx + eax]
    cmp r8d, CAL_SIZE
    ja .done
    push rcx
    push rsi
    lea rsi, [rsi + rcx + 2]
    lea rdi, [caldata]
    add rdi, rdx
    mov ecx, eax
    rep movsb
    pop rsi
    pop rcx
    add edx, eax
    mov dword [patched], 1
.next:
    add ecx, eax
    add ecx, 2
    jmp .l
.done:
    ret

; Read ECX bytes into RDI from address EAX downwards (buffer[i] = byte at
; address - i), from the EEPROM or the OTP. CF on error.
read_bytes:
    push rax
    push rbx
    push rcx
    push rdx
    push rdi
    mov ebx, eax
.l:
    test ecx, ecx
    jz .ok
    test ebx, ebx
    js .err
    mov eax, ebx
    call src_byte
    jc .err
    stosb
    dec ebx
    dec ecx
    jmp .l
.ok:
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    clc
    ret
.err:
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    stc
    ret

; EAX = byte address -> AL = byte. CF on error.
src_byte:
    push rbx
    push rcx
    push rdx
    mov ebx, eax
    cmp byte [src_kind], 0
    jne .otp
    shr eax, 1                  ; EEPROM: 16-bit words
    call eeprom_word
    jc .err
    mov ecx, ebx
    and ecx, 1
    shl ecx, 3
    shr eax, cl
    jmp .ok
.otp:
    shr eax, 2                  ; OTP: 32-bit words
    call otp_word
    jc .err
    mov ecx, ebx
    and ecx, 3
    shl ecx, 3
    shr eax, cl
.ok:
    and eax, 0xFF
    pop rdx
    pop rcx
    pop rbx
    clc
    ret
.err:
    pop rdx
    pop rcx
    pop rbx
    stc
    ret

eeprom_word:                    ; EAX = word number -> EAX
    cmp eax, [cached_word]
    je .cached
    mov [cached_word], eax
    push rcx
    push rdx
    push r8
    push r9
    mov edx, eax
    shl edx, 2
    add edx, AR5416_EEPROM_OFFSET
    call rd                     ; the read starts the EEPROM access
    mov edx, AR_EEPROM_STATUS_DATA
    mov ecx, AR_EEPROM_BUSY
    xor r8d, r8d
    mov r9d, 100
    call wait_reg
    jc .fail
    call rd
    and eax, 0xFFFF
    mov [cached_val], eax
    pop r9
    pop r8
    pop rdx
    pop rcx
.cached:
    mov eax, [cached_val]
    clc
    ret
.fail:
    mov dword [cached_word], -1
    pop r9
    pop r8
    pop rdx
    pop rcx
    stc
    ret

otp_word:                       ; EAX = word number -> EAX
    cmp eax, [cached_word]
    je .cached
    mov [cached_word], eax
    push rcx
    push rdx
    push r8
    push r9
    mov edx, eax
    shl edx, 2
    add edx, AR9300_OTP_BASE
    call rd                     ; the read starts the OTP access
    mov edx, AR9300_OTP_STATUS
    mov ecx, 7
    mov r8d, 4                  ; STATUS_VALID
    mov r9d, 2
    call wait_reg
    jc .fail
    mov edx, AR9300_OTP_READ_DATA
    call rd
    mov [cached_val], eax
    pop r9
    pop r8
    pop rdx
    pop rcx
.cached:
    mov eax, [cached_val]
    clc
    ret
.fail:
    mov dword [cached_word], -1
    pop r9
    pop r8
    pop rdx
    pop rcx
    stc
    ret

; =============================================================================
;  Output
; =============================================================================
ps:                             ; RSI = string
    push rdi
    mov rdi, rsi
    api PUTS
    pop rdi
    ret

pnl:
    push rdi
    mov rdi, 10
    api PUTC
    pop rdi
    ret

pcolor_line:                    ; RSI = string, EDI = colour; then newline
    api COLOR
    call ps
    mov rdi, 0xD8DEE9
    api COLOR
    jmp pnl

ptitle:
    mov edi, 0xFFD166
    jmp pcolor_line
pgood:
    mov edi, 0x50FA7B
    jmp pcolor_line
pbad:
    mov edi, 0xFF6B6B
    jmp pcolor_line
pwarn:
    mov edi, 0xFFB86C
    jmp pcolor_line

phex:                           ; RAX, ECX digits
    push rax
    push rbx
    push rcx
    push rdx
    push rdi
    mov rdx, rax
    mov ebx, 16
    sub ebx, ecx
    shl ebx, 2
    push rcx
    mov ecx, ebx
    rol rdx, cl
    pop rcx
.l:
    rol rdx, 4
    mov eax, edx
    and eax, 15
    lea rbx, [hexd]
    movzx edi, byte [rbx + rax]
    api PUTC
    loop .l
    pop rdi
    pop rdx
    pop rcx
    pop rbx
    pop rax
    ret

phex0x:
    push rsi
    lea rsi, [s_0x]
    call ps
    pop rsi
    jmp phex

pdec:                           ; RAX
    push rdi
    mov rdi, rax
    api PRINT_DEC
    pop rdi
    ret

p_bdf:                          ; EAX = bus/dev/fn << 8 -> "bb:dd.f"
    push rax
    shr eax, 16
    and eax, 0xFF
    mov ecx, 2
    call phex
    mov rdi, ':'
    api PUTC
    mov eax, [rsp]
    shr eax, 11
    and eax, 31
    mov ecx, 2
    call phex
    mov rdi, '.'
    api PUTC
    pop rax
    shr eax, 8
    and eax, 7
    mov ecx, 1
    jmp phex

; =============================================================================
;  Data
; =============================================================================
hexd        db '0123456789ABCDEF'
s_0x        db '0x', 0
s_title     db 'AR9462 wireless adapter - stage 1: detect and identify (v3, diagnostics)', 0
s_no_card   db '  No AR9462 (PCI ID 168C:0034) found.', 0
s_found     db '  Found the card at PCI ', 0
s_ids       db ' [168C:0034]', 0
s_bar       db '  Registers (BAR0) at ', 0
s_no_bar    db '  The firmware did not assign the card a memory address (BAR0).', 0
s_power     db '  PCI power state D', 0
s_now_d0    db ', switched to D0', 0
s_cmd       db '  PCI command register ', 0
s_mem_on    db ', memory access already on', 0
s_mem_enabled db ', memory access now enabled', 0
s_srev      db '  Revision register (0x4020) = ', 0
s_no_regs   db '  The registers cannot be read (the card did not answer).', 0
s_chip      db '  Chip: ', 0
s_ar9462    db 'AR9462', 0
s_rev20     db ' revision 2.0', 0
s_rev21     db ' revision 2.1', 0
s_rev_unknown db ' (unknown revision)', 0
s_version   db 'version ', 0
s_revision  db ', revision ', 0
s_not_9462  db '  This is not the AR9462 revision this driver expects.', 0
s_old_srev  db '  Unexpected revision register format.', 0
s_rtc_before db '  Power state before: ', 0
s_rtc_after db '  Power state now:    ', 0
s_rtc_shutdown db 'shut down', 0
s_rtc_on    db 'on', 0
s_rtc_sleep db 'asleep', 0
s_rtc_wakeup db 'waking up', 0
s_rtc_other db 'unknown', 0
s_open_paren db ' (', 0
s_waking    db '  Power-on reset and wake-up... ', 0
s_ok        db 'OK', 0
s_failed    db 'FAILED: the chip did not report "on" in time.', 0
s_phy_id    db '  Radio (PHY) chip ID = ', 0
s_cal_found db '  Calibration data found in ', 0
s_eeprom    db 'EEPROM', 0
s_otp       db 'OTP memory', 0
s_at        db ' at ', 0
s_no_cal    db '  No calibration data found in EEPROM or OTP.', 0
s_blocks    db '  Valid data blocks: ', 0
s_mac       db '  MAC address: ', 0
s_no_mac    db '(not in the stored patches)', 0
s_done      db '  Stage 1 complete.', 0
s_raw       db '  Raw bytes, from the base address down:', 10, '    ', 0
s_raw_indent db '    ', 0
s_read_err  db '(read error)', 0
s_block_at  db '  Block at ', 0
s_header    db ': header ', 0
s_code      db '-> code ', 0
s_ref       db ', template ', 0
s_len       db ', length ', 0
s_bad_len   db ' - length not plausible, skipped', 0
s_sum       db ', sum ', 0
s_stored    db ' stored ', 0
s_sum_ok    db ' OK', 0
s_sum_bad   db ' MISMATCH', 0
s_photo     db '  Please send a photo of this screen.', 10, 0

sources:                        ; kind (0 = EEPROM, 1 = OTP), base address
    db 0
    dd 0x3FF
    db 0
    dd 0xFFF
    db 0
    dd 0x1FF
    db 1
    dd 0x3FF
    db 1
    dd 0x1FF
    db 0xFF

CAL_SIZE    equ 2048
align 8
bar0        dq 0
pci_addr    dd 0
srev        dd 0
mac_version dd 0
mac_rev     dd 0
wa_val      dd 0
cptr        dd 0
code        dd 0
length      dd 0
blocks      dd 0
patched     dd 0
shown       dd 0
cached_word dd -1
cached_val  dd 0
hdr         dd 0
src_kind    db 0
align 8
caldata     times CAL_SIZE db 0
block       times 1024 + 16 db 0
