; =============================================================================
;  wifi.asm - Qualcomm Atheros AR9462 wireless adapter driver for AsmOS
;
;  Stage 2: receiver bring-up.
;      run wifi.bin
;  Finds and wakes the card (stage 1), rebuilds its calibration data, then for
;  channels 1, 6 and 11 runs the ath9k chip reset (register tables, board
;  values, channel, calibration, noise floor), receives for a few seconds
;  using the card's DMA, counts frames and lists the networks whose beacons
;  were heard. It only listens: nothing is transmitted.
;
;  Build: nasm -f bin wifi.asm -o wifi.bin   (needs the three .inc files:
;  ar9462_regs.inc, ar9462_tables.inc, ar9300_templates.inc, generated from
;  the Linux sources by tools/gen-ar9462-*.py). Needs the AsmOS ALLOC_DMA call.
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
%include "ar9462_regs.inc"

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
AR_RTC_RC_MAC_COLD equ 2
AR_RTC_RESET    equ 0x7040
AR_RTC_STATUS   equ 0x7044
AR_RTC_STATUS_M equ 0x0F
RTC_SHUTDOWN    equ 1
RTC_ON          equ 2
AR_RTC_FORCE_WAKE equ 0x704C
AR_PHY_CHIP_ID  equ 0x9818
AR9300_OTP_BASE equ 0x14000
AR9300_OTP_STATUS equ 0x15F18
AR9300_OTP_READ_DATA equ 0x15F1C

AR_SREV_VERSION_9462 equ 0x280

; ---- helpers for register access in the reset code ----
%macro WR 2                     ; register, value
    mov edx, %1
    mov eax, %2
    call wr
%endmacro
%macro SETB 2                   ; register, bits
    mov edx, %1
    mov eax, %2
    call set_bits
%endmacro
%macro CLRB 2
    mov edx, %1
    mov eax, %2
    call clr_bits
%endmacro
%macro RMWF 3                   ; register, field (mask; FIELD_S is its shift), value
    mov edx, %1
    mov ecx, %2
    mov r8d, %2 %+ _S
    mov eax, %3
    call rmw_field
%endmacro
%macro DELAY_MS 1
    push rdi
    mov rdi, %1
    api SLEEP
    pop rdi
%endmacro

NBUF_HP     equ 16              ; receive buffers (ath9k: HP queue depth 16)
NBUF_LP     equ 64              ; (LP queue holds up to 128)
NBUF        equ NBUF_HP + NBUF_LP
BUF_SIZE    equ 4096
RXS_LEN     equ 48              ; struct ar9003_rxs written by the card
LISTEN_MS   equ 3000            ; time on each channel
RX_FILTER   equ 0x00080037      ; UCAST MCAST BCAST BEACON PROM CONTROL_WRAPPER
MAX_NETS    equ 40
NET_SIZE    equ 48              ; bssid 6, ssid len 1, ssid 32, channel 1, rssi 1
DEFAULT_NF  equ -95             ; ath9k's ATH_DEFAULT_NOISE_FLOOR, for dBm

    lea rsi, [s_title]
    call ptitle
%ifdef SELFTEST
    jmp selftest
%endif
%ifdef DRYRUN
    ; Test build only: run the whole sequence against RAM standing in for
    ; the card's registers (revision, "chip on" and "OTP ready" preset), to
    ; catch crashes in code paths that otherwise only run on the hardware.
    mov rdi, 0x20000
    api ALLOC_DMA
    test rax, rax
    jz .no_dma
    mov [bar0], rax
    mov dword [rax + AR_SREV], 0x0028F2FF
    mov dword [rax + AR_RTC_STATUS], RTC_ON
    mov dword [rax + AR9300_OTP_STATUS], 4
    lea rsi, [s_dryrun]
    call pwarn
    jmp .dry_start
%endif

    ; ---- 1. find the card, enable memory and bus mastering ----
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
    call pnl
    mov edx, 0x10
    call cfg_rd
    test eax, 1
    jnz .bar_bad
    mov r12d, eax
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
    jz .bar_bad
    mov [bar0], r13
    call power_d0
    mov edx, 0x04               ; memory space + bus master (receive DMA)
    call cfg_rd
    movzx eax, ax
    or eax, 6
    mov edx, 0x04
    call cfg_wr

    ; ---- 2. this driver's tables are for AR9462 revision 2.0 ----
    mov edx, AR_SREV
    call rd
    mov ecx, eax
    and ecx, 0xFFFC0000
    shr ecx, 12
    shr eax, 8
    and eax, 0x0F
    cmp ecx, AR_SREV_VERSION_9462
    jne .wrong_chip
    cmp eax, 2
    jne .wrong_chip
    lea rsi, [s_chip_ok]
    call ps
    call pnl

    ; ---- 3. wake the chip, read the calibration data ----
.dry_start:
    call chip_wake
    jc .wake_failed
    call read_caldata
    call show_caldata
    call compute_chainmasks

    ; ---- 4. receive buffers (below 4 GB, for the card's 32-bit DMA) ----
    mov rdi, NBUF * BUF_SIZE
    api ALLOC_DMA
    test rax, rax
    jz .no_dma
    mov [dma_base], rax

    ; ---- 5. channels 1, 6 and 11: full reset, then listen ----
    mov dword [net_count], 0
    lea rbx, [channels]
.channel:
    movzx eax, word [rbx]
    test eax, eax
    jz .channels_done
    mov [freq], eax
    movzx eax, byte [rbx + 2]
    mov [chan_num], eax
    push rbx
    call do_channel
    pop rbx
    add rbx, 4
    jmp .channel
.channels_done:
    call show_networks
    lea rsi, [s_photo]
    call ps
    xor eax, eax
    ret

.bar_bad:
    lea rsi, [s_no_bar]
    call pbad
    mov eax, 4
    ret
.wrong_chip:
    lea rsi, [s_wrong_chip]
    call pbad
    mov eax, 5
    ret
.wake_failed:
    lea rsi, [s_wake_failed]
    call pbad
    lea rsi, [s_photo]
    call ps
    mov eax, 2
    ret
.no_dma:
    lea rsi, [s_no_dma]
    call pbad
    mov eax, 6
    ret

; One channel: reset the chip for it, receive for LISTEN_MS, report.
do_channel:
    lea rsi, [s_channel]
    call ps
    mov eax, [chan_num]
    call pdec
    lea rsi, [s_open_paren]
    call ps
    mov eax, [freq]
    call pdec
    lea rsi, [s_mhz]
    call ps
    call hw_reset
    jc .reset_failed
    lea rsi, [s_reset_ok]
    call ps
    cmp byte [agc_ok], 0
    jne .cal_ok
    lea rsi, [s_cal_timeout]
    call ps
    jmp .cal_done
.cal_ok:
    lea rsi, [s_cal_ok]
    call ps
.cal_done:
    call pnl
    mov dword [frames], 0
    mov dword [frames_ok], 0
    mov dword [frames_crc], 0
    mov dword [frames_phy], 0
    mov dword [frames_other], 0
    mov dword [beacons], 0
    call rx_start
    call listen
    call rx_stop
    call show_stats
    ret
.reset_failed:
    lea rsi, [s_reset_failed]
    call ps
    mov rsi, [fail_step]
    call ps
    call pnl
    call show_regs
    ret

; =============================================================================
;  Chip reset for a channel (ath9k_hw_reset, AR9462, 2.4 GHz HT20)
;  CF=1 on failure, with fail_step pointing to a description.
; =============================================================================
hw_reset:
    mov edx, AR_DEF_ANTENNA     ; saved across the reset, as ath9k does
    call rd
    test eax, eax
    jnz .ant
    mov eax, 1
.ant:
    mov [save_def_ant], eax
    mov edx, AR_STA_ID1
    call rd
    and eax, AR_STA_ID1_BASE_RATE_11B
    mov [save_sta_id1], eax

    WR AR_PHY_ACTIVE, AR_PHY_ACTIVE_DIS     ; mark_phy_inactive

    ; ath9k_hw_chip_reset: cold reset if DMA was running
    xor r12d, r12d
    mov edx, AR_Q_TXE
    call rd
    test eax, eax
    jnz .cold
    mov edx, AR_CR
    call rd
    test eax, AR_CR_RXE
    jz .reset_type
.cold:
    mov r12d, 1
.reset_type:
    mov eax, r12d
    call set_reset
    lea rcx, [s_step_reset]
    jc .fail
    call set_power_awake
    lea rcx, [s_step_wake]
    jc .fail
    ; ath9k_hw_init_pll (AR9003: refdiv 5, div 0x2c)
    WR AR_RTC_PLL_CONTROL, (5 << AR_RTC_9300_PLL_REFDIV_S) | (0x2C << AR_RTC_9300_PLL_DIV_S)
    DELAY_MS 1
    WR AR_RTC_SLEEP_CLK, AR_RTC_FORCE_DERIVED_CLK

    SETB AR_GPIO_INPUT_EN_VAL, AR_GPIO_JTAG_DISABLE

    call process_ini
    lea rcx, [s_step_tables]
    call alive
    jc .fail
    WR AR_PHY_MODE, AR_PHY_MODE_DYNAMIC     ; set_rfmode (2.4 GHz)
    call set_delta_slope
    call board_values
    lea rcx, [s_step_board]
    call alive
    jc .fail
    call reset_opmode
    call set_channel
    lea rcx, [s_step_channel]
    call alive
    jc .fail
    SETB AR_STA_ID1, AR_STA_ID1_PRESERVE_SEQNUM
    mov edx, AR_USEC            ; init_global_settings: 44 MHz MAC clock
    call rd
    and eax, ~AR_USEC_USEC
    or eax, 44 - 1
    call wr
    call set_dma
    WR AR_OBS, 8

    ; init_bb: activate the PHY, wait for the synthesizer
    mov edx, AR_PHY_RX_DELAY
    call rd
    and eax, AR_PHY_RX_DELAY_DELAY
    WR AR_PHY_ACTIVE, AR_PHY_ACTIVE_EN
    DELAY_MS 1

    call init_cal
    lea rcx, [s_step_cal]
    call alive
    jc .fail
    call load_nf
    call start_nfcal
    clc
    ret
.fail:
    mov [fail_step], rcx
    stc
    ret

; CF=1 if the card no longer answers (registers read as all ones)
alive:
    push rax
    push rdx
    mov edx, AR_SREV
    call rd
    cmp eax, 0xFFFFFFFF
    pop rdx
    pop rax
    je .dead
    clc
    ret
.dead:
    stc
    ret

; ath9k_hw_set_reset: warm (EAX=0) or cold (EAX=1) MAC reset. CF on timeout.
set_reset:
    push r12
    mov r12d, eax
    call write_wa
    WR AR_RTC_FORCE_WAKE, 3     ; FORCE_WAKE_EN | FORCE_WAKE_ON_INT
    mov edx, AR_INTR_SYNC_CAUSE
    call rd
    test eax, AR_INTR_SYNC_TIMEOUTS
    jz .no_timeout
    WR AR_INTR_SYNC_ENABLE, 0
    WR AR_RC, AR_RC_HOSTIF
.no_timeout:
    mov eax, AR_RTC_RC_MAC_WARM
    test r12d, r12d
    jz .flags
    or eax, AR_RTC_RC_MAC_COLD
.flags:
    mov edx, AR_RTC_RC
    call wr
    DELAY_MS 1
    WR AR_RTC_RC, 0
    mov edx, AR_RTC_RC
    mov ecx, 3
    xor r8d, r8d
    mov r9d, 100
    call wait_reg
    jc .ret
    WR AR_RC, 0
    clc
.ret:
    pop r12
    ret

; ath9k_hw_set_power_awake. CF on timeout.
set_power_awake:
    call write_wa
    SETB AR_RTC_FORCE_WAKE, 1
    mov ecx, 10
.poll:
    mov edx, AR_RTC_STATUS
    call rd
    and eax, AR_RTC_STATUS_M
    cmp eax, RTC_ON
    je .awake
    DELAY_MS 1
    SETB AR_RTC_FORCE_WAKE, 1
    dec ecx
    jnz .poll
    stc
    ret
.awake:
    CLRB AR_STA_ID1, AR_STA_ID1_PWR_SAV
    clc
    ret

; ar9003_hw_process_ini for 2.4 GHz HT20, then override_ini,
; set_channel_regs and set_chain_masks
process_ini:
    lea rsi, [ini_main]
    call write_table
    movzx eax, byte [caldata + EEP_TXRXGAIN]   ; rx gain table: bits 3:0
    and eax, 0x0F
    lea rsi, [ini_rxgain0]
    cmp eax, 1
    jne .rx2
    lea rsi, [ini_rxgain1]
.rx2:
    cmp eax, 2
    jne .rx3
    lea rsi, [ini_rxgain2]
.rx3:
    cmp eax, 3
    jne .rx_go
    lea rsi, [ini_rxgain3]
.rx_go:
    call write_table
    movzx eax, byte [caldata + EEP_TXRXGAIN]   ; tx gain table: bits 7:4
    shr eax, 4
    lea rsi, [ini_txgain0]
    test eax, eax
    jz .tx_go
    lea rsi, [ini_txgain1]
    cmp eax, 1
    je .tx_go
    lea rsi, [ini_txgain4]
    cmp eax, 4
    jne .tx_none
.tx_go:
    call write_table
.tx_none:
    ; override_ini
    SETB AR_DIAG_SW, AR_DIAG_RX_DIS | AR_DIAG_RX_ABORT
    mov edx, AR_PCU_MISC_MODE2
    call rd
    and eax, ~AR_ADHOC_MCAST_KEYID_ENABLE
    or eax, AR_AGG_WEP_ENABLE_FIX | AR_AGG_WEP_ENABLE | AR_PCU_MISC_MODE2_CFP_IGNORE
    call wr
    WR AR_GLB_SWREG_DISCONT_MODE, AR_GLB_SWREG_DISCONT_EN_BT_WLAN
    mov edx, AR_PHY_TX_IQCAL_CONTROL_0
    call rd
    and eax, AR_PHY_TX_IQCAL_CONTROL_0_ENABLE_TXIQ_CAL
    mov [en_txiq], eax
    mov edx, AR_PHY_CL_CAL_CTL
    call rd
    and eax, AR_PHY_CL_CAL_ENABLE
    mov [en_clcal], eax
    ; set_channel_regs
    mov edx, AR_PHY_GEN_CTRL
    call rd
    or eax, AR_PHY_GC_HT_EN | AR_PHY_GC_SHORT_GI_40 | AR_PHY_GC_SINGLE_HT_LTF1
    and eax, ~AR_PHY_GC_GF_DETECT_EN
    call wr
    WR AR_2040_MODE, 0
    WR AR_GTXTO, 25 << AR_GTXTO_TIMEOUT_LIMIT_S
    WR AR_CST, 0xF << AR_CST_TIMEOUT_LIMIT_S
    jmp set_chain_masks

set_chain_masks:
    mov edx, AR_PHY_RX_CHAINMASK
    mov eax, [rxmask]
    call wr
    mov edx, AR_PHY_CAL_CHAINMASK
    call wr
    mov edx, AR_SELFGEN_MASK
    mov eax, [txmask]
    jmp wr

; RSI = table of (register, value) pairs ending with register 0xFFFFFFFF
write_table:
    push rax
    push rdx
    push rsi
.l:
    mov edx, [rsi]
    cmp edx, 0xFFFFFFFF
    je .done
    mov eax, [rsi + 4]
    call wr_fast
    inc dword [ini_writes]
    add rsi, 8
    jmp .l
.done:
    pop rsi
    pop rdx
    pop rax
    ret

; ar9003_hw_set_delta_slope for the channel's centre frequency
set_delta_slope:
    mov eax, 0x64000000
    xor edx, edx
    div dword [freq]
    mov r12d, eax               ; coef_scaled
    call delta_vals
    RMWF AR_PHY_TIMING3, AR_PHY_TIMING3_DSC_MAN, r9d
    RMWF AR_PHY_TIMING3, AR_PHY_TIMING3_DSC_EXP, r10d
    mov eax, r12d               ; short GI: 9/10 of the coefficient
    imul eax, eax, 9
    xor edx, edx
    mov ecx, 10
    div ecx
    mov r12d, eax
    call delta_vals
    RMWF AR_PHY_SGI_DELTA, AR_PHY_SGI_DSC_MAN, r9d
    RMWF AR_PHY_SGI_DELTA, AR_PHY_SGI_DSC_EXP, r10d
    ret

; ath9k_hw_get_delta_slope_vals: R12D = coef -> R9D = mantissa, R10D = exponent
delta_vals:
    bsr ecx, r12d               ; highest set bit
    jnz .have
    xor ecx, ecx
.have:
    mov eax, 14 + 24            ; coef_exp = 14 - (bit - COEF_SCALE_S)
    sub eax, ecx
    mov r10d, eax
    mov ecx, 24 - 1             ; man = coef + (1 << (24 - exp - 1))
    sub ecx, r10d
    mov eax, 1
    shl eax, cl
    add eax, r12d
    mov ecx, 24                 ; mantissa = man >> (24 - exp)
    sub ecx, r10d
    shr eax, cl
    mov r9d, eax
    sub r10d, 16
    ret

; ath9k_hw_reset_opmode + set_operating_mode (station), and our MAC address
reset_opmode:
    mov edx, AR_STA_ID0
    mov eax, [caldata + 2]
    call wr
    mov edx, AR_STA_ID1
    call rd
    and eax, ~AR_STA_ID1_SADH_MASK
    movzx ecx, word [caldata + 6]
    or eax, ecx
    or eax, [save_sta_id1]
    or eax, AR_STA_ID1_RTS_USE_DEF
    call wr
    WR AR_BSSMSKL, 0xFFFFFFFF
    WR AR_BSSMSKU, 0xFFFF
    mov edx, AR_DEF_ANTENNA
    mov eax, [save_def_ant]
    call wr
    WR AR_BSS_ID0, 0
    WR AR_BSS_ID1, 0
    WR AR_ISR, 0xFFFFFFFF
    WR AR_RSSI_THR, 0x700
    CLRB AR_CFG, AR_CFG_AP_ADHOC_INDICATION
    mov edx, AR_STA_ID1
    call rd
    and eax, ~(AR_STA_ID1_STA_AP | AR_STA_ID1_ADHOC)
    or eax, AR_STA_ID1_KSRCH_MODE
    jmp wr

; ar9003_hw_set_channel: fractional synthesizer, 2 GHz mode
set_channel:
    mov eax, [freq]             ; CHANSEL_2G = freq * 0x10000 / 15
    shl eax, 16
    xor edx, edx
    mov ecx, 15
    div ecx
    mov r12d, eax
    WR AR_PHY_SYNTH_CONTROL, 1 << 29
    RMWF AR_PHY_65NM_CH0_SYNTH4, AR_PHY_SYNTH4_LONG_SHIFT_SELECT, 1
    mov eax, r12d
    shl eax, 2
    or eax, 1 << 30             ; fractional mode
    mov edx, AR_PHY_65NM_CH0_SYNTH7
    call wr
    or eax, 1 << 31             ; load the channel
    jmp wr

; ath9k_hw_set_dma (AR9003 part)
set_dma:
    mov edx, AR_TXCFG
    call rd
    and eax, ~AR_TXCFG_DMASZ_MASK
    or eax, AR_TXCFG_DMASZ_128B
    call wr
    mov edx, AR_RXCFG
    call rd
    and eax, ~AR_RXCFG_DMASZ_MASK
    or eax, AR_RXCFG_DMASZ_128B
    call wr
    WR AR_RXFIFO_CFG, 0x200
    RMWF AR_RXBP_THRESH, AR_RXBP_THRESH_HP, 1
    RMWF AR_RXBP_THRESH, AR_RXBP_THRESH_LP, 1
    WR AR_DATABUF_SIZE, (BUF_SIZE - RXS_LEN) & AR_DATABUF_SIZE_MASK
    WR AR_PCU_TXBUF_CTRL, AR_PCU_TXBUF_CTRL_USABLE_SIZE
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

wr_fast:                        ; EDX = register, EAX = value (no read-back)
    push rbx
    mov rbx, [bar0]
    mov [rbx + rdx], eax
    pop rbx
    ret

rmw_field:                      ; EDX = register, ECX = mask, R8D = shift, EAX = value
    push rax
    push rcx
    push r9
    mov r9d, eax
    push rcx
    mov ecx, r8d
    shl r9d, cl
    pop rcx
    and r9d, ecx
    call rd
    not ecx
    and eax, ecx
    or eax, r9d
    call wr
    pop r9
    pop rcx
    pop rax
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
    mov eax, 2                  ; ath9k starts from the default template
    call load_template
    mov dword [tmpl_used], 2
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
    cmp eax, edx
    jne .skip_block
    inc dword [blocks]
    cmp dword [code], 0         ; uncompressed: the whole structure
    je .plain
    cmp dword [code], 3         ; block patches
    jne .skip_block
    movzx eax, byte [hdr]       ; reference template: (b0 & 0x1F) |
    and eax, 0x1F               ;   ((b1 >> 2) & 0x20)
    movzx ecx, byte [hdr + 1]
    shr ecx, 2
    and ecx, 0x20
    or eax, ecx
    jz .patch                   ; 0: patch what we have
    call load_template
    jc .skip_block              ; unknown template: ath9k skips the block
    mov [tmpl_used], eax
.patch:
    call apply_patches
    jmp .skip_block
.plain:
    mov ecx, [length]           ; uncompressed: must be the whole structure
    cmp ecx, EEP_SIZE
    jne .skip_block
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
    sub dword [cptr], 4
    js .summary
    jmp .block
.summary:
    lea rsi, [s_blocks]
    call ps
    mov eax, [blocks]
    call pdec
    lea rsi, [s_template]
    call ps
    mov eax, [tmpl_used]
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

; EAX = template id -> the template copied into caldata. CF if unknown.
load_template:
    push rcx
    push rsi
    push rdi
    lea rsi, [eep_templates]
.l:
    movzx ecx, byte [rsi]
    cmp ecx, 0xFF
    je .nf
    cmp ecx, eax
    je .found
    add rsi, 1 + EEP_SIZE
    jmp .l
.found:
    inc rsi
    lea rdi, [caldata]
    mov ecx, EEP_SIZE
    rep movsb
    pop rdi
    pop rsi
    pop rcx
    clc
    ret
.nf:
    pop rdi
    pop rsi
    pop rcx
    stc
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
    cmp r8d, EEP_SIZE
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
;  Board values from the calibration data (ath9k_hw_ar9300_set_board_values,
;  the parts that apply to the AR9462 on 2.4 GHz)
; =============================================================================
board_values:
    ; xpa_bias_level_apply (AR9462: CH0_TOP)
    movzx r9d, byte [caldata + EEP_XPA_BIAS]
    RMWF AR_CH0_TOP, AR_CH0_TOP_XPABIASLVL, r9d

    ; ant_ctrl_apply: antenna switch tables
    mov r9d, [caldata + EEP_ANT_COMMON]
    RMWF AR_PHY_SWITCH_COM, AR_SWITCH_TABLE_COM_AR9462_ALL, r9d
    movzx r9d, word [caldata + EEP_SWITCH_SPDT]     ; WLAN/BT shared antenna
    RMWF AR_PHY_GLB_CONTROL, AR_SWITCH_TABLE_COM_SPDT_ALL, r9d
    SETB AR_PHY_GLB_CONTROL, AR_BTCOEX_CTRL_SPDT_ENABLE
    mov r9d, [caldata + EEP_ANT_COMMON2]
    RMWF AR_PHY_SWITCH_COM_2, AR_SWITCH_TABLE_COM2_ALL, r9d
    cmp dword [rxmask], 2       ; only chain 1: it drives chain 0's switch
    jne .chains
    movzx r9d, word [caldata + EEP_ANT_CHAIN + 2]
    RMWF AR_PHY_SWITCH_CHAIN_0, AR_SWITCH_TABLE_ALL, r9d
.chains:
    mov r10d, [rxmask]
    or r10d, [txmask]
    test r10d, 1
    jz .chain1
    movzx r9d, word [caldata + EEP_ANT_CHAIN]
    RMWF AR_PHY_SWITCH_CHAIN_0, AR_SWITCH_TABLE_ALL, r9d
.chain1:
    test r10d, 2
    jz .drive
    movzx r9d, word [caldata + EEP_ANT_CHAIN + 2]
    RMWF AR_PHY_SWITCH_CHAIN_1, AR_SWITCH_TABLE_ALL, r9d

.drive:                         ; drive_strength_apply
    test byte [caldata + EEP_MISC], 1
    jz .atten
    mov edx, AR_PHY_65NM_CH0_BIAS1
    call rd
    and eax, ~0x00FFFFC0
    or eax, (5 << 21) | (5 << 18) | (5 << 15) | (5 << 12) | (5 << 9) | (5 << 6)
    call wr
    mov edx, AR_PHY_65NM_CH0_BIAS2
    call rd
    and eax, 0x0000001F
    or eax, (5 << 29) | (5 << 26) | (5 << 23) | (5 << 20) | (5 << 17) | (5 << 14) | (5 << 11) | (5 << 8) | (5 << 5)
    call wr
    mov edx, AR_PHY_65NM_CH0_BIAS4
    call rd
    and eax, 0x007FFFFF
    or eax, (5 << 29) | (5 << 26) | (5 << 23)
    call wr

.atten:                         ; atten_apply: external attenuation per chain
    cmp dword [rxmask], 2
    jne .atten_chains
    movzx r9d, byte [caldata + EEP_XATTEN_DB + 1]
    RMWF AR_PHY_EXT_ATTEN_CTL_0, AR_PHY_EXT_ATTEN_CTL_XATTEN1_DB, r9d
    movzx r9d, byte [caldata + EEP_XATTEN_MARGIN + 1]
    RMWF AR_PHY_EXT_ATTEN_CTL_0, AR_PHY_EXT_ATTEN_CTL_XATTEN1_MARGIN, r9d
.atten_chains:
    test dword [txmask], 1
    jz .atten1
    movzx r9d, byte [caldata + EEP_XATTEN_DB]
    RMWF AR_PHY_EXT_ATTEN_CTL_0, AR_PHY_EXT_ATTEN_CTL_XATTEN1_DB, r9d
    movzx r9d, byte [caldata + EEP_XATTEN_MARGIN]
    RMWF AR_PHY_EXT_ATTEN_CTL_0, AR_PHY_EXT_ATTEN_CTL_XATTEN1_MARGIN, r9d
.atten1:
    test dword [txmask], 2
    jz .regulator
    movzx r9d, byte [caldata + EEP_XATTEN_DB + 1]
    RMWF AR_PHY_EXT_ATTEN_CTL_1, AR_PHY_EXT_ATTEN_CTL_XATTEN1_DB, r9d
    movzx r9d, byte [caldata + EEP_XATTEN_MARGIN + 1]
    RMWF AR_PHY_EXT_ATTEN_CTL_1, AR_PHY_EXT_ATTEN_CTL_XATTEN1_MARGIN, r9d

.regulator:                     ; internal_regulator_apply (AR9462)
    test byte [caldata + EEP_FEATURE], 0x10
    jz .reg_off
    mov edx, AR_PHY_PMU1
    mov eax, [caldata + EEP_SWREG]
    call wr
    jmp .tuning
.reg_off:
    RMWF AR_PHY_PMU1, AR_PHY_PMU1_PWD, 1

.tuning:                        ; apply_tuning_caps (crystal)
    test byte [caldata + EEP_FEATURE], 0x40
    jz .mincca
    movzx r9d, byte [caldata + EEP_TUNING]
    and r9d, 0x7F
    RMWF AR_CH0_XTAL, AR_CH0_XTAL_CAPINDAC, r9d
    RMWF AR_CH0_XTAL, AR_CH0_XTAL_CAPOUTDAC, r9d

.mincca:                        ; apply_minccapwr_thresh (2.4 GHz: bit 2)
    test byte [caldata + EEP_MISC_ENABLE], 4
    jz .xpa_off
    test dword [txmask], 1
    jz .mincca1
    movzx r9d, byte [caldata + EEP_NF_THRESH]
    RMWF AR_PHY_CCA_CTRL_0, AR_PHY_EXT_CCA0_THRESH62_1, r9d
.mincca1:
    test dword [txmask], 2
    jz .xpa_off
    movzx r9d, byte [caldata + EEP_NF_THRESH + 1]
    RMWF AR_PHY_CCA_CTRL_1, AR_PHY_EXT_CCA0_THRESH62_1, r9d

.xpa_off:                       ; txend_to_xpa_off_apply
    movzx r9d, byte [caldata + EEP_TXEND_XPA_OFF]
    RMWF AR_PHY_XPA_TIMING_CTL, AR_PHY_XPA_TIMING_CTL_TX_END_XPAB_OFF, r9d
    RMWF AR_PHY_XPA_TIMING_CTL, AR_PHY_XPA_TIMING_CTL_TX_END_XPAA_OFF, r9d
    ret

; =============================================================================
;  Calibration (ar9003_hw_init_cal_pcoem, receive-relevant parts)
; =============================================================================
init_cal:
    mov byte [agc_ok], 0
    call set_chain_masks
    cmp dword [en_clcal], 0     ; carrier-leak cal runs with the AGC cal
    je .no_cl
    SETB AR_PHY_CL_CAL_CTL, AR_PHY_CL_CAL_ENABLE
.no_cl:
    cmp dword [en_txiq], 0      ; no saved calibration data: TX IQ cal off
    je .no_txiq
    CLRB AR_PHY_TX_IQCAL_CONTROL_0, AR_PHY_TX_IQCAL_CONTROL_0_ENABLE_TXIQ_CAL
.no_txiq:
    mov edx, AR_PHY_CL_CAL_CTL
    call rd
    and eax, AR_PHY_CL_CAL_ENABLE
    mov r12d, eax               ; carrier-leak cal enabled?
    jz .agc
    mov edx, AR_PHY_RX_DELAY
    call rd
    mov r13d, eax               ; saved rx delay
    WR AR_PHY_ACTIVE, AR_PHY_ACTIVE_DIS
    DELAY_MS 1
    WR AR_PHY_RX_DELAY, AR_PHY_RX_DELAY_DELAY
    WR AR_PHY_ACTIVE, AR_PHY_ACTIVE_EN
.agc:
    SETB AR_PHY_AGC_CONTROL, AR_PHY_AGC_CONTROL_CAL  ; calibrate the AGC
    mov edx, AR_PHY_AGC_CONTROL
    mov ecx, AR_PHY_AGC_CONTROL_CAL
    xor r8d, r8d
    mov r9d, 100
    call wait_reg
    jc .agc_timeout
    mov byte [agc_ok], 1
.agc_timeout:
    test dword [rxmask], 1      ; manual peak-detector cal per receive chain
    jz .peak1
    xor ebx, ebx
    call peak_cal
.peak1:
    test dword [rxmask], 2
    jz .peak_done
    mov ebx, 1
    call peak_cal
.peak_done:
    test r12d, r12d
    jz .restore
    mov edx, AR_PHY_RX_DELAY
    mov eax, r13d
    call wr
    DELAY_MS 1
.restore:
    jmp set_chain_masks

; ar9003_hw_manual_peak_cal for chain EBX (0 or 1), 2.4 GHz
peak_cal:
    push r12
    push r13
    push r14
    lea r12d, [ebx * 4]
    lea rax, [peak_regs]
    mov r13d, [rax + r12]           ; RXRF_GAINSTAGES(chain)
    mov r14d, [rax + r12 + 8]       ; RXTX2(chain)
    mov eax, [rax + r12 + 16]       ; RXRF_AGC(chain) (not in R15: that
    mov [pk_agc], eax               ;  register holds the API table)
    ; LNA/switch off
    RMWF r13d, AR_PHY_65NM_RXRF_GAINSTAGES_RX_OVERRIDE, 1
    RMWF r13d, AR_PHY_65NM_RXRF_GAINSTAGES_LNAON_CALDC, 0
    RMWF r13d, AR_PHY_65NM_RXRF_GAINSTAGES_LNA2G_GAIN_OVR, 0
    ; RXON off
    RMWF r14d, AR_PHY_65NM_RXTX2_RXON_OVR, 1
    RMWF r14d, AR_PHY_65NM_RXTX2_RXON, 0
    ; AGC on for the calibration
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC_OVERRIDE, 1
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC_ON_OVR, 1
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC_CAL_OVR, 1
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC2G_DBDAC_OVR, 0
    ; successive approximation of the 6-bit DAC
    xor r12d, r12d                  ; total
    mov ebx, 6
.bit:
    mov ecx, ebx
    dec ecx
    mov r9d, 1
    shl r9d, cl                     ; this bit
    lea r9d, [r12d + r9d]           ; test value
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC2G_CALDAC_OVR, r9d
    DELAY_MS 1
    mov edx, [pk_agc]
    call rd
    test eax, AR_PHY_65NM_RXRF_AGC_AGC_OUT
    jnz .next                       ; agc_out set: this bit stays 0
    mov ecx, ebx
    dec ecx
    mov eax, 1
    shl eax, cl
    add r12d, eax
.next:
    dec ebx
    jnz .bit
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC2G_CALDAC_OVR, r12d
    ; back to normal
    RMWF r13d, AR_PHY_65NM_RXRF_GAINSTAGES_RX_OVERRIDE, 0
    RMWF r14d, AR_PHY_65NM_RXTX2_RXON_OVR, 0
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC_CAL_OVR, 0
    pop r14
    pop r13
    pop r12
    ret

; ath9k_hw_loadnf with no history: nominal floor (-127), then -50 as cap
load_nf:
    mov r9d, (-127 << 1) & 0x1FF
    call nf_write
    mov edx, AR_PHY_AGC_CONTROL
    call rd
    test eax, AR_PHY_AGC_CONTROL_NF
    jz .no_stop
    CLRB AR_PHY_AGC_CONTROL, AR_PHY_AGC_CONTROL_NF
.no_stop:
    CLRB AR_PHY_AGC_CONTROL, AR_PHY_AGC_CONTROL_ENABLE_NF
    CLRB AR_PHY_AGC_CONTROL, AR_PHY_AGC_CONTROL_NO_UPDATE_NF
    SETB AR_PHY_AGC_CONTROL, AR_PHY_AGC_CONTROL_NF
    mov edx, AR_PHY_AGC_CONTROL
    mov ecx, AR_PHY_AGC_CONTROL_NF
    xor r8d, r8d
    mov r9d, 25
    call wait_reg
    jc .ret
    mov r9d, (-50 << 1) & 0x1FF
    call nf_write
.ret:
    ret

nf_write:                       ; R9D -> low 9 bits of each chain's CCA register
    test dword [rxmask], 1
    jz .c1
    mov edx, AR_PHY_CCA_0
    call .rmw
.c1:
    test dword [rxmask], 2
    jz .done
    mov edx, AR_PHY_CCA_1
    call .rmw
.done:
    ret
.rmw:
    call rd
    and eax, ~0x1FF
    or eax, r9d
    jmp wr

start_nfcal:
    SETB AR_PHY_AGC_CONTROL, AR_PHY_AGC_CONTROL_ENABLE_NF
    CLRB AR_PHY_AGC_CONTROL, AR_PHY_AGC_CONTROL_NO_UPDATE_NF
    SETB AR_PHY_AGC_CONTROL, AR_PHY_AGC_CONTROL_NF
    ret

; EDX = CCA register -> EAX = measured noise floor (signed dBm), CF if the
; measurement has not finished
read_nf:
    push rdx
    mov edx, AR_PHY_AGC_CONTROL
    call rd
    pop rdx
    test eax, AR_PHY_AGC_CONTROL_NF
    jnz .busy
    call rd
    shr eax, AR_PHY_MINCCA_PWR_S
    and eax, 0x1FF
    shl eax, 23                 ; sign-extend 9 bits
    sar eax, 23
    clc
    ret
.busy:
    stc
    ret

; =============================================================================
;  Receive DMA (AR9003 "EDMA": two FIFOs of buffer addresses; the card
;  writes a 48-byte status at the start of each buffer, then the frame)
; =============================================================================
rx_start:
    xor ebx, ebx                ; clear every buffer's status area
.clear:
    call buf_addr
    mov rdi, rax
    xor eax, eax
    mov ecx, RXS_LEN / 4
    rep stosd
    inc ebx
    cmp ebx, NBUF
    jb .clear
    WR AR_CR, AR_CR_RXE         ; ath9k_hw_rxena
    xor ebx, ebx                ; hand the buffers to the card
.hp:
    call buf_addr
    mov edx, AR_HP_RXDP
    call wr
    inc ebx
    cmp ebx, NBUF_HP
    jb .hp
.lp:
    call buf_addr
    mov edx, AR_LP_RXDP
    call wr
    inc ebx
    cmp ebx, NBUF
    jb .lp
    mov dword [hp_head], 0
    mov dword [lp_head], 0
    ; ath_opmode_init: filter, BSSID mask, multicast filter
    WR AR_RX_FILTER, RX_FILTER
    WR AR_PHY_ERR, 0
    CLRB AR_RXCFG, AR_RXCFG_ZLFDMA
    WR AR_BSSMSKL, 0xFFFFFFFF
    WR AR_BSSMSKU, 0xFFFF
    WR AR_MCAST_FIL0, 0xFFFFFFFF
    WR AR_MCAST_FIL1, 0xFFFFFFFF
    ; ath9k_hw_startpcureceive
    CLRB AR_DIAG_SW, AR_DIAG_RX_DIS | AR_DIAG_RX_ABORT
    ret

; EBX = buffer number -> RAX = its address (also its DMA address)
buf_addr:
    mov eax, ebx
    shl rax, 12
    add rax, [dma_base]
    ret

; Stop the receiver (ath9k_hw_abortpcurecv + ath9k_hw_stopdmarecv)
rx_stop:
    SETB AR_DIAG_SW, AR_DIAG_RX_ABORT | AR_DIAG_RX_DIS
    WR AR_CR, AR_CR_RXD
    mov edx, AR_CR
    mov ecx, AR_CR_RXE
    xor r8d, r8d
    mov r9d, 10
    call wait_reg
    ret

; Receive for LISTEN_MS milliseconds, checking both FIFOs every millisecond.
; A key press ends it early.
listen:
    push rbp
    mov r14d, LISTEN_MS
.tick:
    xor esi, esi                ; HP: buffers 0..15
    mov edi, NBUF_HP
    lea rbp, [hp_head]
    mov r13d, AR_HP_RXDP
    call drain
    mov esi, NBUF_HP            ; LP: buffers 16..79
    mov edi, NBUF_LP
    lea rbp, [lp_head]
    mov r13d, AR_LP_RXDP
    call drain
    api KEY
    test rax, rax
    jnz .done
    DELAY_MS 1
    dec r14d
    jnz .tick
.done:
    pop rbp
    ret

; Process finished buffers of one FIFO, in order.
; ESI = first buffer, EDI = count, RBP = &head, R13D = FIFO register
drain:
    push rbx
.l:
    mov ebx, [rbp]
    add ebx, esi
    call buf_addr
    mov r12, rax                ; buffer
    test dword [r12 + 44], 1    ; status11.AR_RxDone
    jz .done
    mov eax, [r12]              ; ds_info: descriptor id 0x168C, rx status
    shr eax, 16
    cmp eax, 0x168C
    jne .recycle
    test dword [r12], 0xC000    ; AR_TxRxDesc | AR_CtrlStat
    jnz .done
    push rsi                    ; handle_frame uses these registers
    push rdi
    call handle_frame
    pop rdi
    pop rsi
.recycle:
    push rdi                    ; clear the status, give the buffer back
    mov rdi, r12
    xor eax, eax
    mov ecx, RXS_LEN / 4
    rep stosd
    pop rdi
    mov edx, r13d
    mov eax, r12d
    call wr
    mov eax, [rbp]              ; head = (head + 1) % count
    inc eax
    cmp eax, edi
    jb .store
    xor eax, eax
.store:
    mov [rbp], eax
    jmp .l
.done:
    pop rbx
    ret

; R12 = buffer with a received frame
handle_frame:
    inc dword [frames]
    mov eax, [r12 + 44]         ; status11
    test eax, 2                 ; AR_RxFrameOK
    jnz .ok
    test eax, 4                 ; AR_CRCErr
    jz .not_crc
    inc dword [frames_crc]
    ret
.not_crc:
    test eax, 0x10              ; AR_PHYErr
    jz .other
    inc dword [frames_phy]
    ret
.other:
    inc dword [frames_other]
    ret
.ok:
    inc dword [frames_ok]
    mov ecx, [r12 + 8]          ; status2: data length (includes the FCS)
    and ecx, 0xFFF
    lea rsi, [r12 + RXS_LEN]    ; the 802.11 frame
    cmp ecx, 24 + 12 + 4
    jb .ret
    mov al, [rsi]               ; frame control: management, beacon or
    and al, 0x0C                ; probe response
    jnz .ret
    mov al, [rsi]
    shr al, 4
    cmp al, 8
    je .beacon
    cmp al, 5
    jne .ret
.beacon:
    inc dword [beacons]
    movsx r9d, byte [r12 + 23]  ; status5 bits 31:24: combined RSSI
    cmp r9d, -128
    jne .rssi_ok
    xor r9d, r9d
.rssi_ok:
    add r9d, DEFAULT_NF
    cmp r9d, -127               ; keep it within a signed byte
    jge .rssi_in_range
    mov r9d, -127
.rssi_in_range:
    mov r10d, [chan_num]        ; channel: DS parameter set if present
    xor r11d, r11d              ; SSID pointer (0 = none)
    xor r8d, r8d                ; SSID length
    lea rdi, [rsi + 36]         ; information elements
    lea rdx, [rsi + rcx - 4]    ; end (before the FCS)
.ie:
    lea rax, [rdi + 2]
    cmp rax, rdx
    ja .ies_done
    movzx eax, byte [rdi + 1]   ; length
    lea rbx, [rdi + 2 + rax]
    cmp rbx, rdx
    ja .ies_done
    cmp byte [rdi], 0           ; SSID
    jne .not_ssid
    cmp eax, 32
    ja .next_ie
    lea r11, [rdi + 2]
    mov r8d, eax
    jmp .next_ie
.not_ssid:
    cmp byte [rdi], 3           ; DS parameter set: current channel
    jne .next_ie
    test eax, eax
    jz .next_ie
    movzx r10d, byte [rdi + 2]
.next_ie:
    mov rdi, rbx
    jmp .ie
.ies_done:
    lea rbx, [rsi + 16]         ; BSSID (address 3)
    call add_network
.ret:
    ret

; RBX = BSSID, R11 = SSID (R8D bytes), R10D = channel, R9D = signal dBm
add_network:
    push rsi
    lea rsi, [nets]
    xor ecx, ecx
.find:
    cmp ecx, [net_count]
    jae .new
    mov eax, [rsi]
    cmp eax, [rbx]
    jne .next
    mov ax, [rsi + 4]
    cmp ax, [rbx + 4]
    je .update
.next:
    add rsi, NET_SIZE
    inc ecx
    jmp .find
.new:
    cmp ecx, MAX_NETS
    jae .ret
    inc dword [net_count]
    mov eax, [rbx]
    mov [rsi], eax
    mov ax, [rbx + 4]
    mov [rsi + 4], ax
    mov byte [rsi + 40], -128
    mov [rsi + 6], r8b          ; SSID
    push rcx
    push rdi
    lea rdi, [rsi + 7]
    push rsi
    mov rsi, r11
    mov ecx, r8d
    test rsi, rsi
    jz .no_ssid
    rep movsb
.no_ssid:
    pop rsi
    pop rdi
    pop rcx
.update:
    mov [rsi + 39], r10b        ; channel
    movsx eax, byte [rsi + 40]  ; keep the strongest signal seen
    cmp r9d, eax
    jle .ret
    mov [rsi + 40], r9b
.ret:
    pop rsi
    ret

; =============================================================================
;  Reports
; =============================================================================
show_stats:
    lea rsi, [s_heard]
    call ps
    mov eax, [frames]
    call pdec
    lea rsi, [s_frames_ok]
    call ps
    mov eax, [frames_ok]
    call pdec
    lea rsi, [s_ok_crc]
    call ps
    mov eax, [frames_crc]
    call pdec
    lea rsi, [s_crc_phy]
    call ps
    mov eax, [frames_phy]
    call pdec
    lea rsi, [s_phy_beacons]
    call ps
    mov eax, [beacons]
    call pdec
    lea rsi, [s_noise]
    call ps
    mov edx, AR_PHY_CCA_0
    call read_nf
    jc .nf_busy
    movsx rax, eax
    call psdec
    lea rsi, [s_dbm]
    call ps
    jmp .eol
.nf_busy:
    lea rsi, [s_nf_busy]
    call ps
.eol:
    call pnl
    cmp dword [frames], 0
    jne .ret
    call show_regs              ; nothing received: show the receiver state
.ret:
    ret

show_regs:                      ; table: register, label offset in the file
    lea rsi, [s_regs]
    call ps
    lea rbx, [diag_regs]
.l:
    mov edx, [rbx]
    cmp edx, 0xFFFFFFFF
    je .done
    mov esi, [rbx + 4]          ; labels are stored as offsets: add the
    lea rax, [$$]               ; address the program was loaded at
    add rsi, rax
    call ps
    call rd
    mov ecx, 8
    call phex
    add rbx, 8
    jmp .l
.done:
    jmp pnl

show_networks:
    lea rsi, [s_nets]
    call ps
    mov eax, [net_count]
    call pdec
    call pnl
    cmp dword [net_count], 0
    je .ret
    lea rsi, [s_net_head]
    call ps
    lea rbx, [nets]
    xor r12d, r12d
.l:
    cmp r12d, [net_count]
    jae .ret
    lea rsi, [s_indent4]
    call ps
    movzx ecx, byte [rbx + 6]   ; SSID, or "(hidden)"
    xor edx, edx                ; printable characters written
    test ecx, ecx
    jz .hidden
    cmp byte [rbx + 7], 0
    je .hidden
    lea rsi, [rbx + 7]
.ssid:
    movzx edi, byte [rsi]
    cmp edi, 32
    jb .q
    cmp edi, 126
    jbe .p
.q:
    mov edi, '?'
.p:
    api PUTC
    inc rsi
    inc edx
    dec ecx
    jnz .ssid
    jmp .pad
.hidden:
    lea rsi, [s_hidden]
    call ps
    mov edx, 8
.pad:
    cmp edx, 34
    jae .chan
    mov rdi, ' '
    api PUTC
    inc edx
    jmp .pad
.chan:
    movzx eax, byte [rbx + 39]
    cmp eax, 10
    jae .two
    mov rdi, ' '
    api PUTC
.two:
    call pdec
    lea rsi, [s_two_sp]
    call ps
    movsx rax, byte [rbx + 40]
    call psdec
    lea rsi, [s_dbm_sp]
    call ps
    xor ecx, ecx                ; BSSID
.mac:
    movzx eax, byte [rbx + rcx]
    push rcx
    mov ecx, 2
    call phex
    pop rcx
    inc ecx
    cmp ecx, 6
    je .mac_done
    mov rdi, ':'
    api PUTC
    jmp .mac
.mac_done:
    call pnl
    add rbx, NET_SIZE
    inc r12d
    jmp .l
.ret:
    ret

psdec:                          ; RAX = signed number
    test rax, rax
    jns .pos
    push rax
    mov rdi, '-'
    api PUTC
    pop rax
    neg rax
.pos:
    jmp pdec

; Receive-related calibration values, so a photo shows what was applied
show_caldata:
    lea rsi, [s_cal_vals]
    call ps
    movzx eax, byte [caldata + EEP_TXRXMASK]
    mov ecx, 2
    call phex0x
    lea rsi, [s_cv_gain]
    call ps
    movzx eax, byte [caldata + EEP_TXRXGAIN]
    mov ecx, 2
    call phex0x
    lea rsi, [s_cv_feat]
    call ps
    movzx eax, byte [caldata + EEP_FEATURE]
    mov ecx, 2
    call phex0x
    lea rsi, [s_cv_misc]
    call ps
    movzx eax, byte [caldata + EEP_MISC]
    mov ecx, 2
    call phex0x
    call pnl
    lea rsi, [s_cv_ant]
    call ps
    mov eax, [caldata + EEP_ANT_COMMON]
    mov ecx, 8
    call phex0x
    mov rdi, ' '
    api PUTC
    mov eax, [caldata + EEP_ANT_COMMON2]
    mov ecx, 8
    call phex0x
    lea rsi, [s_cv_chains]
    call ps
    movzx eax, word [caldata + EEP_ANT_CHAIN]
    mov ecx, 4
    call phex0x
    mov rdi, ' '
    api PUTC
    movzx eax, word [caldata + EEP_ANT_CHAIN + 2]
    mov ecx, 4
    call phex0x
    lea rsi, [s_cv_spdt]
    call ps
    movzx eax, word [caldata + EEP_SWITCH_SPDT]
    mov ecx, 4
    call phex0x
    lea rsi, [s_cv_xatten]
    call ps
    movzx eax, byte [caldata + EEP_XATTEN_DB]
    call pdec
    mov rdi, '/'
    api PUTC
    movzx eax, byte [caldata + EEP_XATTEN_MARGIN]
    call pdec
    jmp pnl

compute_chainmasks:             ; from txrxMask (ath9k caps), chip has 2 chains
    movzx eax, byte [caldata + EEP_TXRXMASK]
    mov ecx, eax
    and eax, 3
    jnz .rx
    mov eax, 3
.rx:
    mov [rxmask], eax
    shr ecx, 4
    and ecx, 3
    jnz .tx
    mov ecx, 3
.tx:
    mov [txmask], ecx
    ret

%ifdef SELFTEST
; Test build only: exercise the parts that need no hardware.
selftest:
    mov eax, 4                  ; template 4 values
    call load_template
    call show_caldata
    call compute_chainmasks
    lea rsi, [st_masks]
    call ps
    mov eax, [rxmask]
    call pdec
    mov rdi, '/'
    api PUTC
    mov eax, [txmask]
    call pdec
    call pnl
    mov dword [freq], 2412      ; delta slope values for 2412 MHz
    mov eax, 0x64000000
    xor edx, edx
    div dword [freq]
    mov r12d, eax
    call delta_vals
    lea rsi, [st_delta]
    call ps
    mov eax, r9d
    call pdec
    mov rdi, '/'
    api PUTC
    mov eax, r10d
    call pdec
    mov eax, r12d
    imul eax, eax, 9
    xor edx, edx
    mov ecx, 10
    div ecx
    mov r12d, eax
    call delta_vals
    lea rsi, [st_sgi]
    call ps
    mov eax, r9d
    call pdec
    mov rdi, '/'
    api PUTC
    mov eax, r10d
    call pdec
    mov eax, [freq]             ; synthesizer value
    shl eax, 16
    xor edx, edx
    mov ecx, 15
    div ecx
    lea rsi, [st_chansel]
    call ps
    call pdec
    call pnl
    mov dword [chan_num], 1     ; two synthetic beacons and a CRC error
    mov dword [net_count], 0
    lea r12, [st_frame1]
    call handle_frame
    lea r12, [st_frame2]
    call handle_frame
    lea r12, [st_frame1]        ; same network again, stronger signal
    mov byte [r12 + 23], 60
    call handle_frame
    lea r12, [st_frame3]
    call handle_frame
    lea rsi, [st_counts]
    call ps
    mov eax, [frames]
    call pdec
    mov rdi, ' '
    api PUTC
    mov eax, [frames_ok]
    call pdec
    mov rdi, ' '
    api PUTC
    mov eax, [frames_crc]
    call pdec
    mov rdi, ' '
    api PUTC
    mov eax, [beacons]
    call pdec
    call pnl
    call show_networks
    xor eax, eax
    ret

st_masks    db '  rx/tx chain masks: ', 0
st_delta    db '  delta slope 2412 MHz man/exp: ', 0
st_sgi      db ', short GI: ', 0
st_chansel  db ', CHANSEL_2G: ', 0
st_counts   db '  frames/ok/crc/beacons: ', 0
align 8
st_frame1:                      ; beacon "AsmNet", DS channel 6
    dd 0x168C0000, 0, 24 + 12 + 8 + 3 + 3 + 4, 0, 0, 0x28000000
    dd 0, 0, 0, 0, 0, 3
    db 0x80, 0x00, 0, 0, 0xFF,0xFF,0xFF,0xFF,0xFF,0xFF, 0x11,0x22,0x33,0x44,0x55,0x66
    db 0x11,0x22,0x33,0x44,0x55,0x66, 0, 0
    db 0,0,0,0,0,0,0,0, 0x64,0, 0x01,0x04
    db 0, 6, 'AsmNet', 1, 1, 0x82, 3, 1, 6
    db 0, 0, 0, 0
align 8
st_frame2:                      ; probe response, hidden SSID, no DS element
    dd 0x168C0000, 0, 24 + 12 + 2 + 4, 0, 0, 0xB5000000
    dd 0, 0, 0, 0, 0, 3
    db 0x50, 0x00, 0, 0, 0x02,0,0,0,0,1, 0xAA,0xBB,0xCC,0x00,0x11,0x22
    db 0xAA,0xBB,0xCC,0x00,0x11,0x22, 0, 0
    db 0,0,0,0,0,0,0,0, 0x64,0, 0x01,0x04
    db 0, 0
    db 0, 0, 0, 0
align 8
st_frame3:                      ; CRC error
    dd 0x168C0000, 0, 30, 0, 0, 0
    dd 0, 0, 0, 0, 0, 5
    times 32 db 0
%endif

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
s_title     db 'AR9462 wireless adapter - stage 2: receive test (v6)', 0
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
s_chip_ok   db '  Chip: AR9462 revision 2.0', 0
s_wrong_chip db '  This driver needs an AR9462 revision 2.0.', 0
s_wake_failed db '  The chip did not wake up.', 0
s_no_dma    db '  Could not get DMA memory below 4 GB (is BOOTX64.EFI up to date?)', 0
s_template  db ', template ', 0
s_dryrun    db '  DRY RUN: no card, registers are simulated in memory', 0
s_channel   db '  Channel ', 0
s_mhz       db ' MHz): ', 0
s_reset_ok  db 'reset OK', 0
s_cal_ok    db ', receiver calibration OK', 0
s_cal_timeout db ', receiver calibration TIMED OUT', 0
s_reset_failed db 'reset FAILED at ', 0
s_step_reset db 'the MAC reset', 0
s_step_wake db 'wake-up after reset', 0
s_step_tables db 'the register tables (card stopped answering)', 0
s_step_board db 'the board values (card stopped answering)', 0
s_step_channel db 'channel tuning (card stopped answering)', 0
s_step_cal  db 'calibration (card stopped answering)', 0
s_heard     db '    Heard ', 0
s_frames_ok db ' frames: ', 0
s_ok_crc    db ' OK, ', 0
s_crc_phy   db ' CRC errors, ', 0
s_phy_beacons db ' PHY errors; beacons ', 0
s_noise     db '; noise floor ', 0
s_dbm       db ' dBm', 0
s_nf_busy   db 'not measured yet', 0
s_regs      db '    Registers:', 0
s_nets      db '  Networks heard: ', 0
s_net_head  db '    SSID                              Ch Signal   BSSID', 10, 0
s_indent4   db '    ', 0
s_hidden    db '(hidden)', 0
s_two_sp    db '  ', 0
s_dbm_sp    db ' dBm  ', 0
s_cal_vals  db '  Calibration: chains ', 0
s_cv_gain   db ', gain tables ', 0
s_cv_feat   db ', features ', 0
s_cv_misc   db ', misc ', 0
s_cv_ant    db '  Antenna switches ', 0
s_cv_chains db ', chains ', 0
s_cv_spdt   db ', BT/WLAN ', 0
s_cv_xatten db ', attenuation ', 0
s_r_cr      db ' CR=', 0
s_r_diag    db ' DIAG_SW=', 0
s_r_filter  db ' FILTER=', 0
s_r_agc     db ' AGC=', 0
s_r_active  db ' ACTIVE=', 0
s_r_isr     db ' ISR=', 0
s_r_rtc     db ' RTC=', 0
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

channels:                       ; MHz, channel number
    dw 2412
    db 1, 0
    dw 2437
    db 6, 0
    dw 2462
    db 11, 0
    dw 0
peak_regs:
    dd AR_PHY_65NM_RXRF_GAINSTAGES_0, AR_PHY_65NM_RXRF_GAINSTAGES_1
    dd AR_PHY_65NM_RXTX2_0, AR_PHY_65NM_RXTX2_1
    dd AR_PHY_65NM_RXRF_AGC_0, AR_PHY_65NM_RXRF_AGC_1
diag_regs:                      ; register, label (offset in this file)
    dd AR_CR, s_r_cr
    dd AR_DIAG_SW, s_r_diag
    dd AR_RX_FILTER, s_r_filter
    dd AR_PHY_AGC_CONTROL, s_r_agc
    dd AR_PHY_ACTIVE, s_r_active
    dd AR_ISR, s_r_isr
    dd AR_RTC_STATUS, s_r_rtc
    dd 0xFFFFFFFF, 0

%include "ar9300_templates.inc"
%include "ar9462_tables.inc"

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
tmpl_used   dd 0
freq        dd 0
chan_num    dd 0
net_count   dd 0
frames      dd 0
frames_ok   dd 0
frames_crc  dd 0
frames_phy  dd 0
frames_other dd 0
beacons     dd 0
hp_head     dd 0
lp_head     dd 0
save_def_ant dd 0
save_sta_id1 dd 0
en_txiq     dd 0
en_clcal    dd 0
rxmask      dd 3
txmask      dd 3
ini_writes  dd 0
agc_ok      db 0
pk_agc      dd 0
align 8
dma_base    dq 0
fail_step   dq 0
shown       dd 0
cached_word dd -1
cached_val  dd 0
hdr         dd 0
src_kind    db 0
align 8
caldata     times CAL_SIZE db 0
block       times 1024 + 16 db 0
nets        times MAX_NETS * NET_SIZE db 0
