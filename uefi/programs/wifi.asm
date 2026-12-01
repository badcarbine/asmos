; =============================================================================
;  wifi.asm - Qualcomm Atheros AR9462 wireless adapter driver for AsmOS
;
;  Stage 6: scanner, joins open networks, gets an address (DHCP), pings.
;      run wifi.bin          live scan of every 2.4 and 5 GHz channel the
;                            card supports, strongest networks first;
;                            press q to stop and page through the full list
;      run wifi.bin passive  the same without transmitting anything
;      run wifi.bin test     receive/transmit test (channels 1, 6, 11
;                            with frame counts and diagnostics)
;      run wifi.bin join NAME  join an open network: find it, authenticate,
;                            associate, get an IP address by DHCP, ping
;                            the gateway (p: ping another address), and
;                            answer ARP and pings; q disconnects
;  Finds and wakes the card, rebuilds its calibration data, then for each
;  channel runs the ath9k chip reset (register tables, board values, channel,
;  calibration, noise floor) and listens using the card's DMA, collecting
;  beacons and probe responses (SSID, channel, signal, security). On
;  2.4 GHz channels 1-11 and 5 GHz channels 36-48 it also sends a broadcast
;  probe request (at most 15 dBm); replies addressed to us prove that the
;  transmitter works. Long output pauses after each screen.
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
MAX_NETS    equ 128             ; (order[] holds byte indexes)
NET_SIZE    equ 64
; network entry: bssid 6, ssid length 1, ssid 32, then:
N_CHAN      equ 39              ; channel (from the DS element)
N_SIGNAL    equ 40              ; strongest signal in the latest sweep, dBm
N_MAX       equ 41              ; strongest signal ever, dBm
N_SEC       equ 42              ; security: SEC_*
N_FLAGS     equ 43              ; bit 0: replied to our probe request
N_SWEEP     equ 44              ; dword: sweep it was last heard in
N_COUNT     equ 48              ; dword: frames heard
SEC_OPEN    equ 0
SEC_WEP     equ 1
SEC_WPA     equ 2
SEC_WPA2    equ 3
SEC_WPA3    equ 4
SEC_WPA23   equ 5
DEFAULT_NF  equ -95             ; ath9k's ATH_DEFAULT_NOISE_FLOOR, for dBm

    call main_body              ; then leave the card quiet, however it ended
    push rax
    call card_quiet
    pop rax
    ret

main_body:
    mov [args], rsi
    mov byte [paging], 1        ; pause after each screen
    api TEXT_SIZE
    sub edx, 1                  ; leave the last row for the prompt
    cmp edx, 4
    jge .rows_ok
    mov edx, 4
.rows_ok:
%ifdef PAGE_TEST
    mov edx, 8                  ; test builds only: short pages
%endif
    mov [page_rows], edx
    api CLEAR_TEXT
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
    or eax, 0x406               ; + interrupts off: this driver polls
    mov edx, 0x04
    call cfg_wr
    mov byte [pci_owned], 1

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
    mov rdi, 4096               ; transmit descriptor, frame, status ring
    api ALLOC_DMA
    test rax, rax
    jz .no_dma
    mov [tx_base], rax
    mov byte [probing], 1
    mov rsi, [args]
    lea rdi, [w_passive]
    call arg_is
    jne .tx_on
    mov byte [probing], 0
.tx_on:

    ; ---- 5. scan (default) or the detailed receive test ----
    mov dword [net_count], 0
    mov rsi, [args]
    lea rdi, [w_join]
    call arg_is
    jne .not_join
    jmp cmd_join
.not_join:
    mov rsi, [args]
    lea rdi, [w_test]
    call arg_is
    je .test_mode

    call build_channels         ; every channel the card supports
    mov byte [paging], 0        ; the live view redraws itself
    mov byte [scanning], 1
    mov dword [sweep], 0
.sweep:
    inc dword [sweep]
    lea rbx, [chan_list]
.scan_chan:
    movzx eax, word [rbx]
    test eax, eax
    jz .sweep_done
    mov [freq], eax
    movzx eax, byte [rbx + 2]
    mov [chan_num], eax
    push rbx
    call hw_reset
    jc .reset_bad
    mov dword [dwell_ms], SCAN_DWELL_MS
    call rx_start
    call send_probe
    call listen
    call rx_stop
    jmp .drawn
.reset_bad:
    inc dword [resets_failed]
.drawn:
    call draw_live
    call poll_quit
    pop rbx
    cmp byte [quit], 0
    jne .scan_end
    add rbx, 4
    jmp .scan_chan
.sweep_done:
    jmp .sweep
.scan_end:
    api CLEAR_TEXT              ; final list, one screen at a time
    mov dword [lines], 0
    mov byte [paging], 1
    mov byte [scanning], 0
    lea rsi, [s_final]
    call ptitle
    lea rsi, [s_sweeps]
    call ps
    mov eax, [sweep]
    call pdec
    call show_bands
    call pnl
    call show_networks
    xor eax, eax
    ret

.test_mode:                     ; channels 1, 6, 11 with full diagnostics
    mov byte [paging], 1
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
    cmp byte [quit], 0
    jne .channels_done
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
    mov dword [dwell_ms], LISTEN_MS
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
    call show_txpower
    mov dword [frames], 0
    mov dword [frames_ok], 0
    mov dword [frames_crc], 0
    mov dword [frames_phy], 0
    mov dword [frames_other], 0
    mov dword [beacons], 0
    mov dword [probes_sent], 0
    mov dword [tx_ok], 0
    mov dword [tx_fail], 0
    mov dword [replies], 0
    call rx_start
    call send_probe
    call listen
    call rx_stop
    call show_stats
    call show_txstats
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
;  Chip reset for a channel (ath9k_hw_reset, AR9462, HT20, either band)
;  CF=1 on failure, with fail_step pointing to a description.
; =============================================================================
hw_reset:
    call set_band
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
    call set_txpower            ; (ath9k: apply_txpower in process_ini)
    lea rcx, [s_step_power]
    call alive
    jc .fail
    mov eax, AR_PHY_MODE_DYNAMIC            ; set_rfmode: 2.4 GHz
    cmp byte [is5g], 0
    je .rfmode
    mov eax, AR_PHY_MODE_OFDM | AR_PHY_MODE_DYNAMIC | AR_PHY_MODE_DYN_CCK_DISABLE
.rfmode:                                    ; (5 GHz: OFDM, fast clock)
    mov edx, AR_PHY_MODE
    call wr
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
    call tx_init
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

; ar9003_hw_process_ini for HT20 in the current band, then override_ini,
; set_channel_regs and set_chain_masks
process_ini:
    mov r9b, [is5g]
    lea rsi, [ini_main_2g]
    test r9b, r9b
    jz .main
    lea rsi, [ini_main_5g]
.main:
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
    lea rsi, [ini_rxgain2_2g]
    test r9b, r9b
    jz .rx3
    lea rsi, [ini_rxgain2_5g]
.rx3:
    cmp eax, 3
    jne .rx_go
    lea rsi, [ini_rxgain3_2g]
    test r9b, r9b
    jz .rx_go
    lea rsi, [ini_rxgain3_5g]
.rx_go:
    call write_table
    movzx eax, byte [caldata + EEP_TXRXGAIN]   ; tx gain table: bits 7:4
    shr eax, 4
    lea rsi, [ini_txgain0_2g]
    lea rdx, [ini_txgain0_5g]
    test eax, eax
    jz .tx_go
    lea rsi, [ini_txgain1_2g]
    lea rdx, [ini_txgain1_5g]
    cmp eax, 1
    je .tx_go
    lea rsi, [ini_txgain4_2g]
    lea rdx, [ini_txgain4_5g]
    cmp eax, 4
    jne .tx_none
.tx_go:
    test r9b, r9b
    jz .tx_write
    mov rsi, rdx
.tx_write:
    call write_table
.tx_none:
    test r9b, r9b               ; 5 GHz runs on the fast clock
    jz .override
    lea rsi, [ini_fastclock_5g]
    call write_table
.override:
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

; ar9003_hw_set_channel: fractional synthesizer
set_channel:
    mov eax, [freq]
    cmp byte [is5g], 0
    jne .five
    shl eax, 16                 ; CHANSEL_2G = freq * 0x10000 / 15
    xor edx, edx
    mov ecx, 15
    div ecx
    mov r12d, eax
    WR AR_PHY_SYNTH_CONTROL, 1 << 29        ; bMode = 1 (2 GHz)
    jmp .program
.five:
    shl eax, 15                 ; CHANSEL_5G = freq * 0x8000 / 15,
    xor edx, edx                ; halved because the doubler is on
    mov ecx, 15
    div ecx
    shr eax, 1
    mov r12d, eax
    WR AR_PHY_SYNTH_CONTROL, 0              ; bMode = 0 (5 GHz)
.program:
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
    jmp tx_ring_reset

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
    push rsi
    mov rsi, [modal_ptr]        ; this band's modal header (not R15: API)
    ; xpa_bias_level_apply (AR9462: CH0_TOP)
    movzx r9d, byte [rsi + M_XPA_BIAS]
    RMWF AR_CH0_TOP, AR_CH0_TOP_XPABIASLVL, r9d

    ; ant_ctrl_apply: antenna switch tables
    mov r9d, [rsi + M_ANT_COMMON]
    RMWF AR_PHY_SWITCH_COM, AR_SWITCH_TABLE_COM_AR9462_ALL, r9d
    movzx r9d, word [rsi + M_SWITCH_SPDT]           ; WLAN/BT shared antenna
    RMWF AR_PHY_GLB_CONTROL, AR_SWITCH_TABLE_COM_SPDT_ALL, r9d
    SETB AR_PHY_GLB_CONTROL, AR_BTCOEX_CTRL_SPDT_ENABLE
    mov r9d, [rsi + M_ANT_COMMON2]
    RMWF AR_PHY_SWITCH_COM_2, AR_SWITCH_TABLE_COM2_ALL, r9d
    cmp dword [rxmask], 2       ; only chain 1: it drives chain 0's switch
    jne .chains
    movzx r9d, word [rsi + M_ANT_CHAIN + 2]
    RMWF AR_PHY_SWITCH_CHAIN_0, AR_SWITCH_TABLE_ALL, r9d
.chains:
    mov r10d, [rxmask]
    or r10d, [txmask]
    test r10d, 1
    jz .chain1
    movzx r9d, word [rsi + M_ANT_CHAIN]
    RMWF AR_PHY_SWITCH_CHAIN_0, AR_SWITCH_TABLE_ALL, r9d
.chain1:
    test r10d, 2
    jz .drive
    movzx r9d, word [rsi + M_ANT_CHAIN + 2]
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
    mov ecx, 1
    call atten_regs
    mov ebx, AR_PHY_EXT_ATTEN_CTL_0
    call atten_write
.atten_chains:
    test dword [txmask], 1
    jz .atten1
    xor ecx, ecx
    call atten_regs
    mov ebx, AR_PHY_EXT_ATTEN_CTL_0
    call atten_write
.atten1:
    test dword [txmask], 2
    jz .regulator
    mov ecx, 1
    call atten_regs
    mov ebx, AR_PHY_EXT_ATTEN_CTL_1
    call atten_write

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

.mincca:                        ; apply_minccapwr_thresh (2.4 GHz: bit 2,
    mov al, 4                   ;  5 GHz: bit 3)
    cmp byte [is5g], 0
    je .mincca_bit
    mov al, 8
.mincca_bit:
    test [caldata + EEP_MISC_ENABLE], al
    jz .xpa_off
    test dword [txmask], 1
    jz .mincca1
    movzx r9d, byte [rsi + M_NF_THRESH]
    RMWF AR_PHY_CCA_CTRL_0, AR_PHY_EXT_CCA0_THRESH62_1, r9d
.mincca1:
    test dword [txmask], 2
    jz .xpa_off
    movzx r9d, byte [rsi + M_NF_THRESH + 1]
    RMWF AR_PHY_CCA_CTRL_1, AR_PHY_EXT_CCA0_THRESH62_1, r9d

.xpa_off:                       ; txend_to_xpa_off_apply
    movzx r9d, byte [rsi + M_TXEND_XPA_OFF]
    RMWF AR_PHY_XPA_TIMING_CTL, AR_PHY_XPA_TIMING_CTL_TX_END_XPAB_OFF, r9d
    RMWF AR_PHY_XPA_TIMING_CTL, AR_PHY_XPA_TIMING_CTL_TX_END_XPAA_OFF, r9d
    pop rsi
    ret

; ECX = chain -> R9D = attenuation, R10D = margin
atten_regs:
    push rcx
    push rdx
    xor edx, edx
    call atten_get
    mov r9d, eax
    mov ecx, [rsp + 8]
    mov edx, 1
    call atten_get
    mov r10d, eax
    pop rdx
    pop rcx
    ret

; EBX = EXT_ATTEN_CTL register; R9D = attenuation, R10D = margin
atten_write:
    RMWF ebx, AR_PHY_EXT_ATTEN_CTL_XATTEN1_DB, r9d
    RMWF ebx, AR_PHY_EXT_ATTEN_CTL_XATTEN1_MARGIN, r10d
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

; ar9003_hw_manual_peak_cal for chain EBX (0 or 1), current band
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
    cmp byte [is5g], 0
    jne .lna5
    RMWF r13d, AR_PHY_65NM_RXRF_GAINSTAGES_LNA2G_GAIN_OVR, 0
    jmp .lna_done
.lna5:
    RMWF r13d, AR_PHY_65NM_RXRF_GAINSTAGES_LNA5G_GAIN_OVR, 0
.lna_done:
    ; RXON off
    RMWF r14d, AR_PHY_65NM_RXTX2_RXON_OVR, 1
    RMWF r14d, AR_PHY_65NM_RXTX2_RXON, 0
    ; AGC on for the calibration
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC_OVERRIDE, 1
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC_ON_OVR, 1
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC_CAL_OVR, 1
    cmp byte [is5g], 0
    jne .dbdac5
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC2G_DBDAC_OVR, 0
    jmp .dbdac_done
.dbdac5:
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC5G_DBDAC_OVR, 0
.dbdac_done:
    ; successive approximation of the 6-bit DAC
    xor r12d, r12d                  ; total
    mov ebx, 6
.bit:
    mov ecx, ebx
    dec ecx
    mov r9d, 1
    shl r9d, cl                     ; this bit
    lea r9d, [r12d + r9d]           ; test value
    call caldac_write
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
    mov r9d, r12d
    call caldac_write
    ; back to normal
    RMWF r13d, AR_PHY_65NM_RXRF_GAINSTAGES_RX_OVERRIDE, 0
    RMWF r14d, AR_PHY_65NM_RXTX2_RXON_OVR, 0
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC_CAL_OVR, 0
    pop r14
    pop r13
    pop r12
    ret

caldac_write:                   ; R9D -> this band's CALDAC override field
    cmp byte [is5g], 0
    jne .five
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC2G_CALDAC_OVR, r9d
    ret
.five:
    RMWF [pk_agc], AR_PHY_65NM_RXRF_AGC_AGC5G_CALDAC_OVR, r9d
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
    mov byte [rx_on], 1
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
    mov byte [rx_on], 0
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
    mov r14d, [dwell_ms]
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
    call check_tx
    mov eax, [dwell_ms]         ; a second probe half way through
    shr eax, 1
    cmp r14d, eax
    jne .no_probe
    call send_probe
.no_probe:
    api KEY                     ; q stops; in the test any key skips ahead
    test eax, eax
    jz .wait
    or al, 0x20
    cmp al, 'q'
    jne .other_key
    mov byte [quit], 1
    jmp .done
.other_key:
    mov [key_hit], al           ; (p while connected)
    cmp byte [scanning], 0
    je .done
.wait:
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
    call join_frame             ; (replies from the network being joined)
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
    mov byte [reply_flag], 0
    mov al, [rsi]               ; a probe response sent to us?
    cmp al, 0x50
    jne .not_reply
    mov eax, [rsi + 4]
    cmp eax, [caldata + 2]
    jne .not_reply
    mov ax, [rsi + 8]
    cmp ax, [caldata + 6]
    jne .not_reply
    mov byte [reply_flag], 1
    inc dword [replies]
.not_reply:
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
    mov byte [sec_flags], 0
    test byte [rsi + 34], 0x10  ; capability: privacy (encryption required)
    jz .no_privacy
    mov byte [sec_flags], SF_PRIVACY
.no_privacy:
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
    je .chan_ie
    cmp byte [rdi], 61          ; HT operation: primary channel (5 GHz
    jne .not_chan               ;  beacons often have no DS element)
.chan_ie:
    test eax, eax
    jz .next_ie
    movzx r10d, byte [rdi + 2]
    jmp .next_ie
.not_chan:
    cmp byte [rdi], 48          ; RSN: WPA2 / WPA3
    jne .not_rsn
    call parse_rsn
    jmp .next_ie
.not_rsn:
    cmp byte [rdi], 221         ; vendor: Microsoft 00:50:F2 type 1 = WPA
    jne .next_ie
    cmp eax, 4
    jb .next_ie
    cmp dword [rdi + 2], 0x01F25000
    jne .next_ie
    or byte [sec_flags], SF_WPA
.next_ie:
    mov rdi, rbx
    jmp .ie
.ies_done:
    mov al, [sec_flags]         ; security from what was found
    mov ah, SEC_WPA2
    test al, SF_RSN
    jz .no_rsn
    test al, SF_SAE
    jz .sec_set
    mov ah, SEC_WPA3
    test al, SF_OTHER_AKM
    jz .sec_set
    mov ah, SEC_WPA23
    jmp .sec_set
.no_rsn:
    mov ah, SEC_WPA
    test al, SF_WPA
    jnz .sec_set
    mov ah, SEC_WEP
    test al, SF_PRIVACY
    jnz .sec_set
    mov ah, SEC_OPEN
.sec_set:
    mov [sec_code], ah
    lea rbx, [rsi + 16]         ; BSSID (address 3)
    call add_network
.ret:
    ret

SF_RSN       equ 1              ; sec_flags bits
SF_SAE       equ 2
SF_OTHER_AKM equ 4
SF_WPA       equ 8
SF_PRIVACY   equ 16

; RDI = RSN element, EAX = its length: note SAE (WPA3) and other key
; management suites (WPA2). Keeps every register.
parse_rsn:
    push rax
    push rcx
    push rdx
    push rsi
    or byte [sec_flags], SF_RSN
    lea rsi, [rdi + 2]
    mov edx, eax                ; bytes left
    sub edx, 8                  ; version 2, group cipher 4, pairwise count 2
    jl .ret
    movzx ecx, word [rsi + 6]
    add rsi, 8
    shl ecx, 2                  ; pairwise ciphers
    sub edx, ecx
    jl .ret
    add rsi, rcx
    sub edx, 2                  ; key management count
    jl .ret
    movzx ecx, word [rsi]
    add rsi, 2
.akm:
    test ecx, ecx
    jz .ret
    sub edx, 4
    jl .ret
    cmp word [rsi], 0x0F00      ; 00:0F:AC (IEEE)
    jne .other
    cmp byte [rsi + 2], 0xAC
    jne .other
    mov al, [rsi + 3]
    cmp al, 8                   ; SAE
    je .sae
    cmp al, 9                   ; FT over SAE
    je .sae
    cmp al, 24                  ; SAE with group-dependent hash
    je .sae
    cmp al, 25
    je .sae
.other:
    or byte [sec_flags], SF_OTHER_AKM
    jmp .next
.sae:
    or byte [sec_flags], SF_SAE
.next:
    add rsi, 4
    dec ecx
    jmp .akm
.ret:
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

; RBX = BSSID, R11 = SSID (R8D bytes), R10D = channel, R9D = signal dBm,
; [sec_code] = security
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
    je .found
.next:
    add rsi, NET_SIZE
    inc ecx
    jmp .find
.found:                         ; learn a hidden network's name from a
    test r8d, r8d               ; probe response
    jz .update
    test r11, r11
    jz .update
    cmp byte [r11], 0
    je .update
    cmp byte [rsi + 6], 0
    je .ssid
    cmp byte [rsi + 7], 0
    jne .update
    jmp .ssid
.new:
    cmp ecx, MAX_NETS
    jae .ret
    inc dword [net_count]
    push rdi                    ; clear the entry
    push rcx
    mov rdi, rsi
    xor eax, eax
    mov ecx, NET_SIZE / 4
    rep stosd
    pop rcx
    pop rdi
    mov eax, [rbx]
    mov [rsi], eax
    mov ax, [rbx + 4]
    mov [rsi + 4], ax
    mov byte [rsi + N_SIGNAL], -128
    mov byte [rsi + N_MAX], -128
    mov dword [rsi + N_SWEEP], -1
.ssid:
    mov [rsi + 6], r8b
    test r11, r11
    jz .update
    push rcx
    push rdi
    push rsi
    lea rdi, [rsi + 7]
    mov rsi, r11
    mov ecx, r8d
    rep movsb
    pop rsi
    pop rdi
    pop rcx
.update:
    mov [rsi + N_CHAN], r10b
    mov al, [sec_code]
    mov [rsi + N_SEC], al
    inc dword [rsi + N_COUNT]
    mov al, [reply_flag]        ; answered our probe request
    or [rsi + N_FLAGS], al
    mov eax, [sweep]            ; signal: strongest in this sweep
    cmp eax, [rsi + N_SWEEP]
    je .same_sweep
    mov [rsi + N_SWEEP], eax
    mov [rsi + N_SIGNAL], r9b
    jmp .max
.same_sweep:
    movsx eax, byte [rsi + N_SIGNAL]
    cmp r9d, eax
    jle .max
    mov [rsi + N_SIGNAL], r9b
.max:
    movsx eax, byte [rsi + N_MAX]
    cmp r9d, eax
    jle .ret
    mov [rsi + N_MAX], r9b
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

; =============================================================================
;  Stage 3: scanner support
; =============================================================================
SCAN_DWELL_MS equ 250           ; per channel while scanning (beacons: ~102 ms)

; ZF=1 if the argument at RSI is the word at RDI
arg_is:
    push rsi
    push rdi
.l:
    mov al, [rdi]
    test al, al
    jz .end
    mov ah, [rsi]
    or ah, 0x20
    cmp al, ah
    jne .ret
    inc rsi
    inc rdi
    jmp .l
.end:
    mov al, [rsi]
    test al, al
    jz .ret
    cmp al, ' '
.ret:
    pop rdi
    pop rsi
    ret

; chan_list: 2.4 GHz channels 1-13 and the 5 GHz channels, as the card's
; calibration data allows (opFlags bit 1 = 2.4 GHz, bit 0 = 5 GHz)
build_channels:
    lea rdi, [chan_list]
    movzx r8d, byte [caldata + EEP_OPFLAGS]
    test r8d, 3                 ; no band flags at all: assume 2.4 GHz
    jnz .flags_ok
    mov r8d, 2
.flags_ok:
    mov [bands], r8d
    test r8d, 2
    jz .five
    mov ecx, 1
.two:
    imul eax, ecx, 5
    add eax, 2407
    mov [rdi], ax
    mov [rdi + 2], cl
    mov byte [rdi + 3], 0
    add rdi, 4
    inc ecx
    cmp ecx, 13
    jbe .two
.five:
    test r8d, 1
    jz .done
    lea rsi, [chans_5g]
.five_l:
    movzx ecx, byte [rsi]
    test ecx, ecx
    jz .done
    imul eax, ecx, 5
    add eax, 5000
    mov [rdi], ax
    mov [rdi + 2], cl
    mov byte [rdi + 3], 0
    add rdi, 4
    inc rsi
    jmp .five_l
.done:
    mov word [rdi], 0
    ret

; Band for the current frequency: is5g and the matching modal header
set_band:
    mov byte [is5g], 0
    lea rax, [caldata + EEP_MODAL_2G]
    cmp dword [freq], 4800
    jb .store
    mov byte [is5g], 1
    lea rax, [caldata + EEP_MODAL_5G]
.store:
    mov [modal_ptr], rax
    ret

; xatten value for chain ECX: EDX = 0 for the attenuation, 1 for the margin.
; 5 GHz values are interpolated between 5180, 5500 and 5785 MHz when the
; calibration data has the low/high points (ar9003_hw_atten_chain_get*).
atten_get:
    push rbx
    push rsi
    push r8
    push r9
    push r10
    mov rsi, [modal_ptr]
    lea rbx, [rsi + M_XATTEN_DB]
    lea r8, [caldata + EXT2_XATTEN_DB_LOW]
    lea r9, [caldata + EXT2_XATTEN_DB_HIGH]
    test edx, edx
    jz .kind
    lea rbx, [rsi + M_XATTEN_MARGIN]
    lea r8, [caldata + EXT2_XATTEN_MARGIN_LOW]
    lea r9, [caldata + EXT2_XATTEN_MARGIN_HIGH]
.kind:
    movzx eax, byte [rbx + rcx]     ; value at 5500 MHz (or the 2.4 GHz value)
    cmp byte [is5g], 0
    je .ret
    movzx r10d, byte [r8 + rcx]     ; low point; 0 means not calibrated
    test r10d, r10d
    jz .ret
    movzx r9d, byte [r9 + rcx]      ; high point
    mov r8d, eax                    ; mid
    mov ebx, [freq]
    cmp ebx, 5180
    ja .above_low
    mov eax, r10d
    jmp .ret
.above_low:
    cmp ebx, 5785
    jb .inside
    mov eax, r9d
    jmp .ret
.inside:
    cmp ebx, 5500
    je .ret                         ; exactly the mid point
    jb .lower_half
    mov r10d, r8d                   ; 5500..5785: ya = mid, yb = high
    mov r8d, r9d
    mov r9d, 5500
    jmp .interp
.lower_half:                        ; 5180..5500: ya = low, yb = mid
    mov r9d, 5180
.interp:
    ; interpolate(x, xa, xb, ya, yb): bf = 2*(yb-ya)*(x-xa)/(xb-xa);
    ; y = ya + bf/2 + bf%2   (r10 = ya, r8 = yb, r9 = xa)
    mov eax, r8d
    sub eax, r10d
    shl eax, 1
    mov ecx, ebx
    sub ecx, r9d
    imul eax, ecx
    mov ecx, 5500                   ; xb - xa: 320 or 285
    cmp r9d, 5180
    je .span
    mov ecx, 5785
.span:
    sub ecx, r9d
    cdq
    idiv ecx                        ; bf (truncates toward zero, like C)
    mov ecx, eax
    cdq
    mov ebx, 2
    idiv ebx                        ; eax = bf / 2, edx = bf % 2
    add eax, edx
    add eax, r10d
.ret:
    pop r10
    pop r9
    pop r8
    pop rsi
    pop rbx
    ret

; order[] = network indexes, strongest signal (this sweep) first
sort_nets:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    lea rdi, [order]
    lea rbx, [nets]
    mov ecx, [net_count]
    xor eax, eax
.init:
    cmp eax, ecx
    jae .sort
    mov [rdi + rax], al
    inc eax
    jmp .init
.sort:
    mov esi, 1                  ; insertion sort
.outer:
    cmp esi, ecx
    jae .done
    movzx r10d, byte [rdi + rsi]    ; the element to place
    imul eax, r10d, NET_SIZE
    movsx r9d, byte [rbx + rax + N_SIGNAL]
    mov edx, esi
.inner:
    test edx, edx
    jz .place
    movzx r8d, byte [rdi + rdx - 1]
    imul eax, r8d, NET_SIZE
    movsx eax, byte [rbx + rax + N_SIGNAL]
    cmp eax, r9d
    jge .place
    mov [rdi + rdx], r8b
    dec edx
    jmp .inner
.place:
    mov [rdi + rdx], r10b
    inc esi
    jmp .outer
.done:
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

; One table row for network RBX
print_net_row:
    push rbx
    push r12
    lea rsi, [s_indent4]
    test byte [rbx + N_FLAGS], 1
    jz .indent
    lea rsi, [s_replied]        ; "  * ": it answered our probe request
.indent:
    call ps
    movzx ecx, byte [rbx + 6]       ; SSID, or "(hidden)"
    xor edx, edx
    test ecx, ecx
    jz .hidden
    cmp byte [rbx + 7], 0
    je .hidden
    lea r12, [rbx + 7]
.ssid:
    movzx edi, byte [r12]
    cmp edi, 32
    jb .q
    cmp edi, 126
    jbe .p
.q:
    mov edi, '?'
.p:
    api PUTC
    inc r12
    inc edx
    dec ecx
    jnz .ssid
    jmp .pad
.hidden:
    lea rsi, [s_hidden]
    call ps
    mov edx, 8
.pad:
    cmp edx, 33
    jae .chan
    mov rdi, ' '
    api PUTC
    inc edx
    jmp .pad
.chan:
    movzx eax, byte [rbx + N_CHAN]  ; channel, right-aligned in 3
    cmp eax, 100
    jae .c3
    mov rdi, ' '
    api PUTC
    cmp eax, 10
    jae .c3
    api PUTC
.c3:
    call pdec
    lea rsi, [s_two_sp]
    call ps
    movsx rax, byte [rbx + N_SIGNAL] ; signal
    cmp rax, -100
    jle .sig
    mov rdi, ' '
    api PUTC
.sig:
    call psdec
    lea rsi, [s_dbm_sp]
    call ps
    movzx eax, byte [rbx + N_SEC]   ; security
    cmp eax, SEC_WPA23
    jbe .sec
    xor eax, eax
.sec:
    shl eax, 4
    lea rsi, [sec_names]
    add rsi, rax
    call ps
    xor ecx, ecx                    ; BSSID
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
    pop r12
    pop rbx
    ret

; The live view, redrawn after every channel
draw_live:
    api CLEAR_TEXT
    mov dword [lines], 0
    lea rsi, [s_title]
    call ptitle
    lea rsi, [s_live_sweep]
    call ps
    mov eax, [sweep]
    call pdec
    lea rsi, [s_live_chan]
    call ps
    mov eax, [chan_num]
    call pdec
    lea rsi, [s_open_paren]
    call ps
    mov eax, [freq]
    call pdec
    lea rsi, [s_live_mhz]
    call ps
    mov eax, [frames]
    call pdec
    lea rsi, [s_live_frames]
    call ps
    mov eax, [net_count]
    call pdec
    lea rsi, [s_live_nets]
    call ps
    call probe_allowed_any
    jc .no_tx_status
    lea rsi, [s_live_probes]
    call ps
    mov eax, [probes_sent]
    call pdec
    lea rsi, [s_live_conf1]
    call ps
    mov eax, [tx_ok]
    call pdec
    lea rsi, [s_live_conf2]
    call ps
    lea rsi, [s_live_replies]
    call ps
    mov eax, [replies]
    call pdec
.no_tx_status:
    lea rsi, [s_live_q]
    call ps
    mov r12d, [page_rows]           ; rows left for the table: all but the
    sub r12d, 4                     ; title, status, heading, "+N more"
    cmp dword [resets_failed], 0
    je .no_fail
    dec r12d
    lea rsi, [s_live_fail1]         ; and a line about failed resets
    call ps
    mov eax, [resets_failed]
    call pdec
    lea rsi, [s_live_fail2]
    call ps
    mov rsi, [fail_step]
    call ps
    mov rdi, ')'
    api PUTC
    call pnl
.no_fail:
    lea rsi, [s_net_head]
    call ps
    call sort_nets
    cmp r12d, 1
    jge .rows_ok
    mov r12d, 1
.rows_ok:
    xor r13d, r13d
.l:
    cmp r13d, [net_count]
    jae .done
    cmp r13d, r12d
    jae .more
    lea rax, [order]
    movzx eax, byte [rax + r13]
    imul eax, eax, NET_SIZE
    lea rbx, [nets]
    add rbx, rax
    call print_net_row
    inc r13d
    jmp .l
.more:
    lea rsi, [s_more_nets1]
    call ps
    mov eax, [net_count]
    sub eax, r13d
    call pdec
    lea rsi, [s_more_nets2]
    call ps
    call pnl
.done:
    ret

; The full list (final screen and test mode), paged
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
    call sort_nets
    xor r13d, r13d
.l:
    cmp r13d, [net_count]
    jae .legend
    lea rax, [order]
    movzx eax, byte [rax + r13]
    imul eax, eax, NET_SIZE
    lea rbx, [nets]
    add rbx, rax
    call print_net_row
    inc r13d
    jmp .l
.legend:
    cmp dword [replies], 0
    je .ret
    lea rsi, [s_legend]
    call ps
.ret:
    ret

; ---- paging ----
; After ps: count the line breaks in the text at RSI
count_lines:
    push rax
    push rsi
.l:
    lodsb
    test al, al
    jz .done
    cmp al, 10
    jne .l
    inc dword [lines]
    jmp .l
.done:
    pop rsi
    pop rax
    ret

; Before more output on a full screen: wait for a key (q quits), then clear

page_check:
    cmp byte [paging], 0
    je .ret
    push rax
    mov eax, [lines]
    cmp eax, [page_rows]
    pop rax
    jb .ret
    push rdi
    push rax
    lea rdi, [s_page]
    api PUTS
    api GETKEY
    or al, 0x20
    cmp al, 'q'
    je safe_quit
    api CLEAR_TEXT
    mov dword [lines], 0
    pop rax
    pop rdi
.ret:
    ret

show_bands:                     ; ", bands: 2.4 GHz + 5 GHz"
    lea rsi, [s_bands]
    call ps
    test byte [bands], 2
    jz .five
    lea rsi, [s_band_2]
    call ps
    test byte [bands], 1
    jz .ret
    lea rsi, [s_band_and]
    call ps
.five:
    test byte [bands], 1
    jz .ret
    lea rsi, [s_band_5]
    call ps
.ret:
    ret

; Stop everything the card might still do once the program has ended:
; receive and transmit DMA, its interrupts, and finally bus mastering
card_quiet:
    cmp qword [bar0], 0
    je .ret
    cmp byte [rx_on], 0
    je .rx_off
    call rx_stop
.rx_off:
    WR AR_Q_TXD, 0x3FF          ; all transmit queues off
    WR AR_IER, 0
    WR AR_IMR, 0
    WR AR_INTR_ASYNC_ENABLE, 0
    WR AR_INTR_SYNC_ENABLE, 0
    cmp byte [pci_owned], 0
    je .ret
    mov edx, 0x04               ; PCI: no more DMA from the card
    call cfg_rd
    movzx eax, ax
    and eax, ~4
    or eax, 0x400
    mov edx, 0x04
    call cfg_wr
    mov byte [pci_owned], 0
.ret:
    ret

; q pressed? (sets quit)
poll_quit:
    api KEY
    test eax, eax
    jz .ret
    or al, 0x20
    cmp al, 'q'
    jne .ret
    mov byte [quit], 1
.ret:
    ret

; Leave from anywhere, with the card quiet first
safe_quit:
    call card_quiet
    mov rdi, 10
    api PUTC
    xor edi, edi
    api EXIT


; =============================================================================
;  Stage 4: transmitting (probe requests)
;  ath9k: ar9003_set_txdesc, ath9k_hw_resettxqueue, the EDMA status ring and
;  ath9k_hw_ar9300_set_txpower (target powers, open-loop power control)
; =============================================================================
TX_Q        equ 1               ; hardware queue (QCU/DCU) used
TXS_COUNT   equ 32              ; transmit status ring entries
TXS_SIZE    equ 36              ; struct ar9003_txs
TX_FRAME_OFF equ 512            ; frame, after the 128-byte descriptor
TXS_OFF     equ 2048            ; status ring, in the same page
TX_FRAME2_OFF equ 1280          ; second frame buffer (descriptor at 128)
PWR_CAP     equ 30              ; at most 15 dBm (half-dB units), whatever
                                ; the calibration data allows

; ---- transmit power (after the register tables) ----
set_txpower:
    push rbx
    call target_powers
    jmp txpower_write

; Target powers for 1 Mbps CCK and 6 Mbps OFDM at [freq] -> pwr_cck/ofdm
target_powers:
    push rbx
    mov ebx, [freq]
    lea rsi, [caldata + EEP_TGT_FBIN_2G]    ; OFDM 6-24 Mbps target power
    lea rdi, [caldata + EEP_TGT_2G]
    mov ecx, NUM_TGT_2G
    cmp byte [is5g], 0
    je .ofdm
    lea rsi, [caldata + EEP_TGT_FBIN_5G]
    lea rdi, [caldata + EEP_TGT_5G]
    mov ecx, NUM_TGT_5G
.ofdm:
    mov r8d, TGT_LEGACY_SIZE
    xor r9d, r9d
    call load_points
    call power_interp
    call cap_power
    mov [pwr_ofdm], eax
    mov [pwr_cck], eax
    cmp byte [is5g], 0
    jne .done
    lea rsi, [caldata + EEP_TGT_FBIN_CCK]   ; CCK 1 Mbps target power
    lea rdi, [caldata + EEP_TGT_CCK]
    mov ecx, NUM_TGT_CCK
    call load_points
    call power_interp
    call cap_power
    mov [pwr_cck], eax
.done:
    pop rbx
    ret

txpower_write:                  ; ar9003_hw_tx_power_regwrite (RBX pushed)
    WR AR_PHY_TX_FORCED_GAIN, 0
    mov r8d, [pwr_ofdm]
    imul r8d, r8d, 0x01010101   ; the same power in all four bytes
    mov r9d, [pwr_cck]
    imul r9d, r9d, 0x01010101
    xor ecx, ecx
.rate:
    mov eax, r8d                ; OFDM and HT rates
    cmp ecx, 3
    jne .not3
    mov eax, r9d                ; 3: CCK 5.5/11
.not3:
    cmp ecx, 2
    jne .not2
    mov eax, r9d                ; 2: CCK 1L, (reserved), 2L, 2S
    and eax, 0xFFFF00FF
.not2:
    cmp ecx, 8
    jne .not8
    mov eax, r8d                ; 8: cck, ofdm, cck, ofdm (duplicates)
    and eax, 0xFF00FF00
    mov edx, r9d
    and edx, 0x00FF00FF
    or eax, edx
.not8:
    lea edx, [rcx * 4 + AR_PHY_POWER_TX_RATE_0]
    call wr
    inc ecx
    cmp ecx, 12
    jb .rate
    mov eax, [pwr_cck]          ; self-generated frames (ACK, CTS)
    cmp byte [is5g], 0
    je .selfgen
    mov eax, [pwr_ofdm]
.selfgen:
    mov edx, eax
    shl edx, AR_TPC_CTS_S
    or eax, edx
    or eax, (0x3F << AR_TPC_CHIRP_S) | (0x3F << AR_TPC_RPT_S)
    mov edx, AR_TPC
    call wr
    WR AR_PHY_PWRTX_MAX, 0      ; per-packet power control off
    mov ebx, [freq]
    call cal_apply
    pop rbx
    ret

cap_power:                      ; EAX = u8 target power -> capped
    movzx eax, al
    cmp eax, PWR_CAP
    jbe .ok
    mov eax, PWR_CAP
.ok:
    ret

; ar9003_hw_calibration_apply + power_control_override (EBX = frequency)
cal_apply:
    call cal_values
    mov ecx, [corr0]            ; REG_RMW: (reg & ~mask) | (correction << 16)
    mov edx, AR_PHY_TPC_11_B0
    call .olpc
    test dword [txmask], 2
    jz .est
    mov ecx, [corr1]
    mov edx, AR_PHY_TPC_11_B1
    call .olpc
.est:                           ; open-loop power control on
    RMWF AR_PHY_TPC_6_B0, AR_PHY_TPC_6_ERROR_EST_MODE, 3
    test dword [txmask], 2
    jz .slope
    RMWF AR_PHY_TPC_6_B1, AR_PHY_TPC_6_ERROR_EST_MODE, 3
.slope:                         ; temperature compensation
    RMWF AR_PHY_TPC_19, AR_PHY_TPC_19_ALPHA_THERM, [temp_slope]
    RMWF AR_PHY_TPC_19_B1, AR_PHY_TPC_19_B1_ALPHA_THERM, [temp_slope]
    RMWF AR_PHY_TPC_18, AR_PHY_TPC_18_THERM_CAL_VALUE, [therm_cal]
    ret
.olpc:
    call rd
    and eax, ~AR_PHY_TPC_OLPC_GAIN_DELTA
    shl ecx, AR_PHY_TPC_OLPC_GAIN_DELTA_S
    or eax, ecx
    jmp wr

; The calibration values for frequency EBX: corr0, corr1 (power correction
; per chain), therm_cal (temperature at calibration), temp_slope
cal_values:
    push r12
    xor r12d, r12d              ; chain 0
    call cal_points
    call cal_interp
    mov [corr0], eax
    add rdi, CAL_TEMP_MEAS - CAL_REF_POWER
    xor r9d, r9d
    call load_points
    call cal_interp
    mov [therm_cal], eax
    mov r12d, 1                 ; chain 1
    call cal_points
    call cal_interp
    mov [corr1], eax
    mov rsi, [modal_ptr]        ; temperature slope
    movsx eax, byte [rsi + M_TEMP_SLOPE]
    cmp byte [is5g], 0
    je .slope_set
    test byte [caldata + EEP_MISC], 0x20
    jz .slope_3
    lea rsi, [caldata + EEP_CAL_PIER_5G]
    lea rdi, [caldata + EXT1_TEMP_SLOPE_EXT]
    mov ecx, 8
    mov r8d, 1
    mov r9d, 1
    call load_points
    call power_interp
    jmp .slope_set
.slope_3:
    movsx edx, byte [caldata + EXT2_TEMP_SLOPE_LOW]
    test edx, edx
    jz .slope_set
    mov dword [pi_f], 5180
    mov [pi_v], edx
    mov dword [pi_f + 4], 5500
    mov [pi_v + 4], eax
    mov dword [pi_f + 8], 5785
    movsx edx, byte [caldata + EXT2_TEMP_SLOPE_HIGH]
    mov [pi_v + 8], edx
    mov ecx, 3
    call power_interp
.slope_set:
    mov [temp_slope], eax
    pop r12
    ret

; Calibration piers of chain R12D for this band -> pi_f/pi_v (refPower),
; ECX = count; RDI is left at the chain's first pier
cal_points:
    lea rsi, [caldata + EEP_CAL_PIER_2G]
    lea rdi, [caldata + EEP_CAL_DATA_2G + CAL_REF_POWER]
    mov ecx, NUM_CAL_PIERS_2G
    cmp byte [is5g], 0
    je .band
    lea rsi, [caldata + EEP_CAL_PIER_5G]
    lea rdi, [caldata + EEP_CAL_DATA_5G + CAL_REF_POWER]
    mov ecx, NUM_CAL_PIERS_5G
.band:
    imul eax, r12d, CAL_DATA_SIZE
    imul eax, ecx
    add rdi, rax
    mov r8d, CAL_DATA_SIZE
    mov r9d, 1                  ; refPower is signed
    jmp load_points

; ECX points: frequency bins at RSI (bytes), values at RDI every R8 bytes
; (signed if R9D = 1) -> pi_f (MHz), pi_v
load_points:
    push rax
    push rcx
    push rdx
    push rsi
    push rdi
    push r10
    lea r10, [pi_f]
    lea rdx, [pi_v]
.l:
    movzx eax, byte [rsi]
    call fbin2freq
    mov [r10], eax
    movzx eax, byte [rdi]
    test r9d, r9d
    jz .unsigned
    movsx eax, byte [rdi]
.unsigned:
    mov [rdx], eax
    inc rsi
    add rdi, r8
    add r10, 4
    add rdx, 4
    dec ecx
    jnz .l
    pop r10
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret

fbin2freq:                      ; EAX = frequency bin -> MHz (ath9k_hw_fbin2freq)
    cmp eax, 0xFF               ; unused
    je .ret
    cmp byte [is5g], 0
    jne .five
    add eax, 2300
    ret
.five:
    imul eax, eax, 5
    add eax, 4800
.ret:
    ret

; The points either side of frequency EBX among ECX points in pi_f/pi_v:
; R8D/R9D = lower point (MHz/value), R10D/R11D = higher; DL bit 0 = lower
; found, bit 1 = higher found
pick:
    push rax
    push rcx
    push rsi
    push rdi
    push r12
    lea rsi, [pi_f]
    lea rdi, [pi_v]
    xor edx, edx
    xor r8d, r8d
    xor r9d, r9d
    mov r10d, 100000
    xor r11d, r11d
.l:
    test ecx, ecx
    jz .done
    mov eax, ebx
    sub eax, [rsi]              ; dx = x - px
    jg .low_check
    test dl, 2                  ; dx <= 0: a higher point
    jz .take_high
    mov r12d, ebx
    sub r12d, r10d
    cmp eax, r12d
    jle .low_check
.take_high:
    mov r10d, [rsi]
    mov r11d, [rdi]
    or dl, 2
.low_check:
    test eax, eax
    jl .next
    test dl, 1                  ; dx >= 0: a lower point
    jz .take_low
    mov r12d, ebx
    sub r12d, r8d
    cmp eax, r12d
    jge .next
.take_low:
    mov r8d, [rsi]
    mov r9d, [rdi]
    or dl, 1
.next:
    add rsi, 4
    add rdi, 4
    dec ecx
    jmp .l
.done:
    pop r12
    pop rdi
    pop rsi
    pop rcx
    pop rax
    ret

; interpolate(EAX = x, R8D = xa, R10D = xb, R9D = ya, R11D = yb) -> EAX
interp:
    push rcx
    push rdx
    sub eax, r8d
    mov ecx, r11d
    sub ecx, r9d
    add ecx, ecx
    imul eax, ecx               ; 2 * (yb - ya) * (x - xa)
    mov ecx, r10d
    sub ecx, r8d
    cdq
    idiv ecx                    ; bf
    mov ecx, 2
    cdq
    idiv ecx
    add eax, edx                ; bf / 2 + bf % 2
    add eax, r9d
    pop rdx
    pop rcx
    ret

; ar9003_hw_power_interpolate: EBX = x, ECX points -> EAX
power_interp:
    push rdx
    push r8
    push r9
    push r10
    push r11
    call pick
    test dl, 1
    jz .no_low
    test dl, 2
    jz .low
    cmp r8d, r10d
    je .low
    mov eax, ebx
    call interp
    jmp .ret
.low:
    mov eax, r9d
    jmp .ret
.no_low:
    mov eax, r11d
    test dl, 2
    jnz .ret
    xor eax, eax
.ret:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    ret

; calibration_apply's choice: interpolate only within 1000 MHz
cal_interp:
    push rdx
    push r8
    push r9
    push r10
    push r11
    call pick
    cmp r8d, r10d
    je .low
    mov eax, ebx
    sub eax, r8d
    cmp eax, 1000
    jge .high
    mov eax, r10d
    sub eax, ebx
    cmp eax, 1000
    jge .low
    mov eax, ebx
    call interp
    jmp .ret
.high:
    mov eax, r10d
    sub eax, ebx
    cmp eax, 1000
    mov eax, r11d
    jl .ret
    xor eax, eax
    jmp .ret
.low:
    mov eax, r9d
.ret:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdx
    ret

; ---- queue (after the channel is set) ----
; ath9k_hw_init_queues + resettxqueue for our queue, SIFS and slot time
tx_init:
    xor ecx, ecx                ; DCU n serves QCU n
.mask:
    lea edx, [rcx * 4 + AR_DQCUMASK_0]
    mov eax, 1
    shl eax, cl
    call wr
    inc ecx
    cmp ecx, 10
    jb .mask
    WR AR_DLCL_IFS_1, (15 << AR_D_LCL_IFS_CWMIN_S) | (1023 << AR_D_LCL_IFS_CWMAX_S) | (2 << AR_D_LCL_IFS_AIFS_S)
    WR AR_DRETRY_LIMIT_1, (32 << AR_D_RETRY_LIMIT_STA_SH_S) | (32 << AR_D_RETRY_LIMIT_STA_LG_S) | (10 << AR_D_RETRY_LIMIT_FR_SH_S)
    WR AR_QMISC_1, AR_Q_MISC_DCU_EARLY_TERM_REQ
    WR AR_DMISC_1, AR_D_MISC_CW_BKOFF_EN | AR_D_MISC_FRAG_WAIT_EN | 2
    WR AR_DCHNTIME_1, 0
    WR AR_Q_DESC_CRCCHK, AR_Q_DESC_CRCCHK_EN
    mov eax, (10 - 2) * 44      ; SIFS 10 us (2.4 GHz) or 16 us, slot 20/9 us,
    mov ecx, 20 * 44            ; in 44 MHz clocks
    cmp byte [is5g], 0
    je .ifs
    mov eax, (16 - 2) * 44
    mov ecx, 9 * 44
.ifs:
    mov edx, AR_D_GBL_IFS_SIFS
    call wr
    mov eax, ecx
    mov edx, AR_D_GBL_IFS_SLOT
    call wr
    mov eax, 64 * 44            ; ACK timeout 64 us (2.4 GHz) / 25 us,
    mov ecx, 48 * 44            ; CTS timeout 48 us / 25 us (ath9k values)
    cmp byte [is5g], 0
    je .timeouts
    mov eax, 25 * 44
    mov ecx, 25 * 44
.timeouts:
    RMWF AR_TIME_OUT, AR_TIME_OUT_ACK, eax
    mov eax, ecx
    RMWF AR_TIME_OUT, AR_TIME_OUT_CTS, eax
    ret

; ath9k_hw_reset_txstatus_ring (from set_dma)
tx_ring_reset:
    mov rax, [tx_base]
    test rax, rax
    jz .ret
    lea rdi, [rax + TXS_OFF]
    push rdi
    xor eax, eax
    mov ecx, TXS_COUNT * TXS_SIZE / 4
    rep stosd
    pop rax
    mov dword [txs_tail], 0
    mov edx, AR_Q_STATUS_RING_START
    call wr
    add eax, TXS_COUNT * TXS_SIZE
    mov edx, AR_Q_STATUS_RING_END
    call wr
.ret:
    ret

; Probes are only sent where every country allows it without radar
; detection: 2.4 GHz channels 1-11, 5 GHz channels 36-48. CF=1: not here.
probe_allowed:
    cmp byte [probing], 0
    je .no
    cmp qword [tx_base], 0
    je .no
    mov eax, [chan_num]
    cmp byte [is5g], 0
    jne .five
    cmp eax, 11
    ja .no
    clc
    ret
.five:
    cmp eax, 48
    ja .no
    clc
    ret
.no:
    stc
    ret

; Send a broadcast probe request (wildcard SSID) on the current channel
send_probe:
    call probe_allowed
    jc .ret
    push rbx
    push rsi
    push rdi
    mov rbx, [tx_base]
    call tx_buf                     ; ---- the frame ----
    mov dword [rdi], 0x00000040     ; probe request, duration 0
    mov dword [rdi + 4], 0xFFFFFFFF ; addr1: broadcast
    mov word [rdi + 8], 0xFFFF
    mov eax, [caldata + 2]          ; addr2: our MAC address
    mov [rdi + 10], eax
    mov ax, [caldata + 6]
    mov [rdi + 14], ax
    mov dword [rdi + 16], 0xFFFFFFFF ; addr3: broadcast
    mov word [rdi + 20], 0xFFFF
    mov eax, [tx_seq]               ; sequence number
    inc dword [tx_seq]
    shl eax, 4
    mov [rdi + 22], ax
    mov word [rdi + 24], 0          ; SSID element, empty = any network
    lea rsi, [rates_2g]
    mov ecx, rates_2g_len
    cmp byte [is5g], 0
    je .rates
    lea rsi, [rates_5g]
    mov ecx, rates_5g_len
.rates:
    push rcx
    lea rdi, [rdi + 26]
    rep movsb
    pop rcx
    lea r8d, [ecx + 26]             ; frame length without the FCS
    mov r9d, 1                      ; broadcast: no ACK
    call tx_frame
    inc dword [probes_sent]
    pop rdi
    pop rsi
    pop rbx
.ret:
    ret

; Transmit the frame at tx_base + TX_FRAME_OFF, R8D bytes (without FCS).
; R9D = 1: broadcast (no ACK); 0: unicast, the card retries until the
; receiver acknowledges it (the status then says "transmitted OK").
tx_frame:
    push rbx
    push rdi
    push rsi
    call tx_buf
    mov rsi, rdi                    ; this buffer's frame
    mov [last_frame], rdi
    mov [last_len], r8d
    mov rbx, [tx_base]
    lea rdi, [rbx]                  ; ---- the descriptor (ar9003_txc) ----
    cmp byte [tx_slot], 0
    je .slot
    add rdi, 128
.slot:
    xor byte [tx_slot], 1           ; the next frame uses the other buffer
    push rdi
    xor eax, eax
    mov ecx, 32
    rep stosd
    pop rdi
    mov eax, (0x168C << 16) | 0xC000 | (TX_Q << 8) | 0x18
    mov [rdi], eax                  ; info: id, tx, control, queue, 24 dwords
    mov edx, esi
    mov [rdi + 8], edx              ; data0
    add eax, edx
    mov edx, r8d
    shl edx, 16
    mov [rdi + 12], edx             ; ctl3: buffer length
    add eax, edx
    mov edx, eax                    ; ctl10: pointer checksum
    shr edx, 16
    movzx eax, ax
    add eax, edx
    movzx eax, ax
    mov [rdi + 40], eax
    lea eax, [r8d + 4]              ; ctl11: frame length (with FCS), power,
    mov edx, [pwr_cck]              ; clear the destination mask
    cmp byte [is5g], 0
    je .pwr
    mov edx, [pwr_ofdm]
.pwr:
    shl edx, 16
    or eax, edx
    or eax, 0x01000000
    mov [rdi + 44], eax
    mov dword [rdi + 52], 1 << 16       ; ctl13: one try at rate series 0
    test r9d, r9d
    jz .unicast
    mov dword [rdi + 48], 0x01000000    ; ctl12: no ACK expected (broadcast)
    jmp .tries
.unicast:
    mov dword [rdi + 52], 8 << 16       ; up to 8 tries until acknowledged
.tries:
    mov eax, 0x1B                       ; ctl14: 1 Mbps CCK (2.4 GHz)
    cmp byte [is5g], 0
    je .rate
    mov eax, 0x0B                       ; or 6 Mbps OFDM (5 GHz)
.rate:
    mov [rdi + 56], eax
    mov dword [rdi + 72], 1 << 2        ; ctl18: chain 0
    mov dword [rdi + 76], 0x20000000    ; ctl19: not sounding
    mov edx, AR_QTXDP_1                 ; hand it to queue 1 (EDMA FIFO)
    mov eax, edi
    call wr
    pop rsi
    pop rdi
    pop rbx
    ret

; Collect finished transmit status entries (non-blocking)
check_tx:
    mov rax, [tx_base]
    test rax, rax
    jz .ret
    push rbx
    push rcx
    push rdi
.l:
    mov ebx, [txs_tail]
    imul ebx, ebx, TXS_SIZE
    lea rbx, [rax + rbx + TXS_OFF]
    test dword [rbx + 32], 1        ; status8: TxDone
    jz .done
    mov ecx, [rbx]
    shr ecx, 16
    cmp ecx, 0x168C
    jne .clear
    mov ecx, [rbx + 12]             ; status3
    test ecx, 1                     ; FrmXmitOK
    jz .failed
    inc dword [tx_ok]
    jmp .clear
.failed:
    inc dword [tx_fail]
    mov [last_txs3], ecx
.clear:
    push rax
    mov rdi, rbx
    xor eax, eax
    mov ecx, TXS_SIZE / 4
    rep stosd
    pop rax
    mov ecx, [txs_tail]
    inc ecx
    cmp ecx, TXS_COUNT
    jb .tail
    xor ecx, ecx
.tail:
    mov [txs_tail], ecx
    jmp .l
.done:
    pop rdi
    pop rcx
    pop rbx
.ret:
    ret

; Test mode: "    TX power: CCK 15 dBm, OFDM 14.5 dBm"
show_txpower:
    lea rsi, [s_txpwr]
    call ps
    cmp byte [is5g], 0
    jne .ofdm
    lea rsi, [s_cck]
    call ps
    mov eax, [pwr_cck]
    call p_halfdb
    lea rsi, [s_comma_ofdm]
    call ps
    jmp .o
.ofdm:
    lea rsi, [s_ofdm]
    call ps
.o:
    mov eax, [pwr_ofdm]
    call p_halfdb
    lea rsi, [s_dbm]
    call ps
    jmp pnl

p_halfdb:                       ; EAX = half-dB units
    push rax
    shr eax, 1
    call pdec
    pop rax
    test eax, 1
    jz .ret
    lea rsi, [s_half]
    call ps
.ret:
    ret

; Test mode: "    Probe requests: sent 1, transmitted 1, failed 0; replies 2"
show_txstats:
    call probe_allowed
    jc .ret
    lea rsi, [s_tx_sent]
    call ps
    mov eax, [probes_sent]
    call pdec
    lea rsi, [s_tx_ok]
    call ps
    mov eax, [tx_ok]
    call pdec
    lea rsi, [s_tx_fail]
    call ps
    mov eax, [tx_fail]
    call pdec
    lea rsi, [s_tx_replies]
    call ps
    mov eax, [replies]
    call pdec
    cmp dword [tx_fail], 0
    je .eol
    lea rsi, [s_tx_status]
    call ps
    mov eax, [last_txs3]
    mov ecx, 8
    call phex0x
.eol:
    call pnl
.ret:
    ret

; =============================================================================
;  Stage 5: joining an open network   (run wifi.bin join NAME)
;  802.11 open-system authentication, then association; afterwards the
;  connection is kept alive with null-data frames until q is pressed.
; =============================================================================
JS_AUTH     equ 1               ; join_state: waiting for these replies
JS_ASSOC    equ 2
JS_UP       equ 3

; Look at a received frame while joining. RSI = frame, ECX = length.
join_frame:
    cmp byte [join_state], 0
    je .ret
    cmp ecx, 24 + 4
    jb .ret
    push rax
    mov eax, [rsi + 10]             ; from our access point?
    cmp eax, [join_bssid]
    jne .done
    mov ax, [rsi + 14]
    cmp ax, [join_bssid + 4]
    jne .done
    mov al, [rsi]
    cmp al, 0x80                    ; its beacons
    jne .not_beacon
    inc dword [ap_beacons]
    jmp .done
.not_beacon:
    mov ah, al                      ; data frames
    and ah, 0x0C
    cmp ah, 0x08
    jne .mgmt
    inc dword [ap_data]
    cmp byte [join_state], JS_UP
    jne .done
    call net_rx
    jmp .done
.mgmt:
    test al, 0x0C                   ; other management frames, to us
    jnz .done
    mov eax, [rsi + 4]
    cmp eax, [caldata + 2]
    jne .done
    mov ax, [rsi + 8]
    cmp ax, [caldata + 6]
    jne .done
    mov al, [rsi]
    cmp al, 0xB0                    ; authentication
    je .auth
    cmp al, 0x10                    ; association response
    je .assoc
    cmp al, 0x30                    ; (reassociation response)
    je .assoc
    cmp al, 0xC0                    ; deauthentication
    je .kicked
    cmp al, 0xA0                    ; disassociation
    je .kicked
    jmp .done
.auth:
    cmp ecx, 24 + 6 + 4
    jb .done
    cmp word [rsi + 26], 2          ; transaction 2: the AP's answer
    jne .done
    mov ax, [rsi + 28]
    mov [auth_status], ax
    mov byte [got_auth], 1
    jmp .done
.assoc:
    cmp ecx, 24 + 6 + 4
    jb .done
    mov ax, [rsi + 26]
    mov [assoc_status], ax
    mov ax, [rsi + 28]
    and ax, 0x3FFF
    mov [assoc_id], ax
    mov byte [got_assoc], 1
    jmp .done
.kicked:
    cmp ecx, 24 + 2 + 4
    jb .done
    mov ah, [rsi]
    mov [kick_type], ah
    mov ax, [rsi + 24]
    mov [kick_reason], ax
    mov byte [got_kick], 1
.done:
    pop rax
.ret:
    ret

; Build a management/data header at the frame buffer: EAX = frame control,
; addr1 = addr3 = the access point. RDI -> just after the header.
join_header:
    call tx_buf
    mov [rdi], ax                   ; frame control
    mov word [rdi + 2], 314         ; duration: SIFS + ACK at 1 Mbps
    cmp byte [is5g], 0
    je .dur
    mov word [rdi + 2], 60          ; (16 + 44 us at 6 Mbps)
.dur:
    mov eax, [join_bssid]
    mov [rdi + 4], eax
    mov [rdi + 16], eax
    mov ax, [join_bssid + 4]
    mov [rdi + 8], ax
    mov [rdi + 20], ax
    mov eax, [caldata + 2]
    mov [rdi + 10], eax
    mov ax, [caldata + 6]
    mov [rdi + 14], ax
    mov eax, [tx_seq]
    inc dword [tx_seq]
    shl eax, 4
    mov [rdi + 22], ax
    add rdi, 24
    ret

; Send the frame built up to RDI as unicast (acknowledged)
join_send:
    push rdi
    call tx_buf
    mov r8, [rsp]
    sub r8, rdi
    pop rdi
    xor r9d, r9d
    jmp tx_frame

send_auth:                      ; open system, transaction 1
    mov eax, 0x00B0
    call join_header
    mov dword [rdi], 0x00010000     ; algorithm 0, transaction 1
    mov word [rdi + 4], 0           ; status
    add rdi, 6
    jmp join_send

send_assoc:
    mov eax, 0x0000
    call join_header
    mov word [rdi], 0x0001          ; capability: ESS
    cmp byte [is5g], 0
    jne .cap
    mov word [rdi], 0x0401          ; (2.4 GHz: + short slot time)
.cap:
    mov word [rdi + 2], 10          ; listen interval
    add rdi, 4
    mov byte [rdi], 0               ; SSID element
    movzx ecx, byte [join_ssid_len]
    mov [rdi + 1], cl
    add rdi, 2
    lea rsi, [join_ssid]
    rep movsb
    lea rsi, [rates_2g]             ; supported rates
    mov ecx, rates_2g_len
    cmp byte [is5g], 0
    je .rates
    lea rsi, [rates_5g]
    mov ecx, rates_5g_len
.rates:
    rep movsb
    jmp join_send

send_null:                      ; keep-alive: null data frame to the AP
    mov eax, 0x0148                 ; data / null, to the distribution system
    call join_header
    jmp join_send

send_deauth:                    ; leaving: reason 3
    mov eax, 0x00C0
    call join_header
    mov word [rdi], 3
    add rdi, 2
    jmp join_send

; Receive for EAX ms in 20 ms steps, stopping early once the byte at RBX
; becomes non-zero (or q is pressed). ZF=0 if it did.
wait_flag:
    push r12
    mov r12d, eax
.l:
    cmp byte [rbx], 0
    jne .ret
    cmp byte [quit], 0
    jne .ret
    mov dword [dwell_ms], 20
    call listen
    sub r12d, 20
    jg .l
    cmp byte [rbx], 0
.ret:
    pop r12
    ret

; "  sent, acknowledged by the access point" / "not acknowledged"
show_ack:
    call check_tx
    lea rsi, [s_j_acked]
    mov eax, [tx_ok]
    cmp eax, [ack_base]
    jne .p
    lea rsi, [s_j_noack]
.p:
    mov eax, [tx_ok]
    mov [ack_base], eax
    jmp ps

cmd_join:
    mov byte [probing], 1
    mov rsi, [args]                 ; the name after "join "
    add rsi, 4
.skip:
    cmp byte [rsi], ' '
    jne .name
    inc rsi
    jmp .skip
.name:
    lea rdi, [join_ssid]
    xor ecx, ecx
.copy:
    mov al, [rsi + rcx]
    test al, al
    jz .copied
    cmp ecx, 32
    jae .copied
    mov [rdi + rcx], al
    inc ecx
    jmp .copy
.copied:
    mov [join_ssid_len], cl
    test ecx, ecx
    jnz .have_name
    lea rsi, [s_j_usage]
    call ps
    mov eax, 1
    ret
.have_name:
    rdtsc                           ; time stamp counter ticks per ms
    mov r8d, eax
    mov r9d, edx
    DELAY_MS 100
    rdtsc
    shl rdx, 32
    or rax, rdx
    shl r9, 32
    or r8, r9
    sub rax, r8
    xor edx, edx
    mov ecx, 100
    div rcx
    mov [tsc_per_ms], rax
%ifdef JOIN_TEST
    ; test builds only: pretend to be associated on channel 1
    mov dword [join_bssid], 0x00000002
    mov word [join_bssid + 4], 0x0100
    mov dword [freq], 2412
    mov dword [chan_num], 1
    mov byte [probing], 0
    call hw_reset
    call rx_start
    jmp .connected
%endif
    ; ---- 1. find it: one sweep of every channel ----
    call build_channels
    mov byte [scanning], 1
    mov dword [sweep], 1
    lea rsi, [s_j_looking]
    call ps
    call p_ssid
    lea rsi, [s_j_quote_dots]
    call ps
    lea rbx, [chan_list]
.find:
    movzx eax, word [rbx]
    test eax, eax
    jz .found_all
    mov [freq], eax
    movzx eax, byte [rbx + 2]
    mov [chan_num], eax
    push rbx
    call hw_reset
    jc .find_next
    mov dword [dwell_ms], SCAN_DWELL_MS
    call rx_start
    call send_probe
    call listen
    call rx_stop
.find_next:
    pop rbx
    cmp byte [quit], 0
    jne .bye
    add rbx, 4
    jmp .find
.found_all:
    call pnl
    call find_ssid                  ; RBX = strongest match, or 0
    test rbx, rbx
    jnz .found
    lea rsi, [s_j_notfound]
    call pbad
    mov eax, 7
    ret
.found:
    mov eax, [rbx]                  ; the access point
    mov [join_bssid], eax
    mov ax, [rbx + 4]
    mov [join_bssid + 4], ax
    movzx eax, byte [rbx + N_CHAN]
    mov [chan_num], eax
    imul ecx, eax, 5                ; channel -> MHz
    add ecx, 2407
    cmp eax, 14
    jbe .freq
    imul ecx, eax, 5
    add ecx, 5000
.freq:
    mov [freq], ecx
    push rbx
    call print_net_row
    pop rbx
    cmp byte [rbx + N_SEC], SEC_OPEN
    je .open
    lea rsi, [s_j_secured]
    call pbad
    mov eax, 8
    ret
.open:
    ; ---- 2. tune to its channel and authenticate ----
    mov byte [probing], 0
    call hw_reset
    jc .reset_failed
    call rx_start
    mov byte [join_state], JS_AUTH
    mov dword [ack_base], 0
    mov r13d, 4                     ; attempts
.auth_try:
    lea rsi, [s_j_auth]
    call ps
    mov byte [got_auth], 0
    call send_auth
    lea rbx, [got_auth]
    mov eax, 500
    call wait_flag
    call show_ack
    cmp byte [got_auth], 0
    jne .auth_reply
    lea rsi, [s_j_noreply]
    call ps
    call pnl
    dec r13d
    jnz .auth_try
    jmp .fail
.auth_reply:
    lea rsi, [s_j_reply]
    call ps
    movzx eax, word [auth_status]
    call p_status
    call pnl
    cmp word [auth_status], 0
    jne .fail
    ; ---- 3. associate ----
    mov byte [join_state], JS_ASSOC
    mov r13d, 4
.assoc_try:
    lea rsi, [s_j_assoc]
    call ps
    mov byte [got_assoc], 0
    call send_assoc
    lea rbx, [got_assoc]
    mov eax, 500
    call wait_flag
    call show_ack
    cmp byte [got_assoc], 0
    jne .assoc_reply
    lea rsi, [s_j_noreply]
    call ps
    call pnl
    dec r13d
    jnz .assoc_try
    jmp .fail
.assoc_reply:
    lea rsi, [s_j_reply]
    call ps
    movzx eax, word [assoc_status]
    call p_status
    cmp word [assoc_status], 0
    jne .fail_eol
    lea rsi, [s_j_aid]
    call ps
    movzx eax, word [assoc_id]
    call pdec
    call pnl
    ; ---- 4. connected: DHCP, ARP, ping; keep it alive until q ----
.connected:
    mov byte [join_state], JS_UP
    lea rsi, [s_j_connected]
    call pgood
    mov byte [paging], 0
    mov dword [up_secs], 0
    mov dword [ticks], 0
    mov dword [ap_beacons], 0
    mov dword [ap_data], 0
    mov dword [nulls_sent], 0
    mov byte [dhcp_state], DH_START
    mov dword [dhcp_last], -100
    mov dword [ping_last], -100
    mov eax, [tx_ok]
    mov [ack_base], eax
    rdtsc                           ; DHCP transaction and ping identifiers
    mov [dhcp_xid], eax
    mov [ping_id], ax
.up:
    mov dword [dwell_ms], 100
    call listen
    call check_tx
    cmp byte [got_kick], 0
    jne .kicked
    cmp byte [quit], 0
    jne .leave
    call net_tick
    inc dword [ticks]
    cmp byte [key_hit], 'p'         ; ping another address
    jne .no_p
    mov byte [key_hit], 0
    call read_ip
    jc .no_p
    mov [ping_ip], eax
    mov dword [ping_sent], 0
    mov dword [ping_got], 0
    mov dword [ping_rtt], 0
.no_p:
    mov byte [key_hit], 0
    mov eax, [ticks]
    xor edx, edx
    mov ecx, 10
    div ecx
    test edx, edx
    jnz .up
    inc dword [up_secs]             ; every second: redraw
    call draw_status
    mov eax, [up_secs]
    xor edx, edx
    mov ecx, 10
    div ecx
    test edx, edx
    jnz .up
    cmp byte [dhcp_state], DH_BOUND ; (pings keep it alive once bound)
    je .up
    call send_null                  ; every 10 seconds
    inc dword [nulls_sent]
    jmp .up
.kicked:
    call pnl
    lea rsi, [s_j_kicked]
    cmp byte [kick_type], 0xC0
    je .kick_kind
    lea rsi, [s_j_disassoc]
.kick_kind:
    call pbad
    lea rsi, [s_j_reason]
    call ps
    movzx eax, word [kick_reason]
    call pdec
    call p_reason
    call pnl
    jmp .bye
.leave:
    mov byte [quit], 0
    call send_deauth                ; let it go out, then stop
    mov dword [dwell_ms], 50
    call listen
    call check_tx
    call pnl
    lea rsi, [s_j_left]
    call pgood
    jmp .bye
.fail_eol:
    call pnl
.fail:
    lea rsi, [s_j_failed]
    call pbad
.bye:
    mov byte [join_state], 0
    cmp byte [rx_on], 0
    je .done
    call rx_stop
.done:
    mov byte [paging], 1
    xor eax, eax
    ret
.reset_failed:
    lea rsi, [s_reset_failed]
    call ps
    mov rsi, [fail_step]
    call ps
    call pnl
    mov eax, 9
    ret

; Strongest network whose name is join_ssid -> RBX (0 if none)
find_ssid:
    push rcx
    push rsi
    push rdi
    push r8
    xor ebx, ebx
    mov r8d, -1000                  ; best signal so far
    lea rsi, [nets]
    xor edx, edx
.l:
    cmp edx, [net_count]
    jae .done
    movzx ecx, byte [rsi + 6]
    cmp cl, [join_ssid_len]
    jne .next
    push rsi
    lea rdi, [join_ssid]
    add rsi, 7
    repe cmpsb
    pop rsi
    jne .next
    movsx eax, byte [rsi + N_SIGNAL]
    cmp eax, r8d
    jle .next
    mov r8d, eax
    mov rbx, rsi
.next:
    add rsi, NET_SIZE
    inc edx
    jmp .l
.done:
    pop r8
    pop rdi
    pop rsi
    pop rcx
    ret

p_ssid:                         ; print join_ssid
    push rcx
    push rsi
    lea rsi, [join_ssid]
    movzx ecx, byte [join_ssid_len]
.l:
    test ecx, ecx
    jz .done
    movzx edi, byte [rsi]
    api PUTC
    inc rsi
    dec ecx
    jmp .l
.done:
    pop rsi
    pop rcx
    ret

p_status:                       ; EAX = 802.11 status code
    test eax, eax
    jnz .code
    lea rsi, [s_j_success]
    jmp ps
.code:
    push rax
    lea rsi, [s_j_refused]
    call ps
    pop rax
    push rax
    call pdec
    pop rax
    lea rsi, [s_st_17]              ; a few common ones
    cmp eax, 17
    je .name
    lea rsi, [s_st_18]
    cmp eax, 18
    je .name
    lea rsi, [s_st_13]
    cmp eax, 13
    je .name
    lea rsi, [s_st_1]
    cmp eax, 1
    je .name
    ret
.name:
    jmp ps

p_reason:                       ; EAX = 802.11 reason code
    lea rsi, [s_rs_4]
    cmp eax, 4
    je .name
    lea rsi, [s_rs_3]
    cmp eax, 3
    je .name
    lea rsi, [s_rs_6]
    cmp eax, 6
    je .name
    lea rsi, [s_rs_7]
    cmp eax, 7
    je .name
    lea rsi, [s_rs_2]
    cmp eax, 2
    je .name
    ret
.name:
    jmp ps

; Connected screen, redrawn every second
draw_status:
    api CLEAR_TEXT
    mov dword [lines], 0
    lea rsi, [s_title]
    call ptitle
    lea rsi, [s_j_up1]
    call ps
    call p_ssid
    lea rsi, [s_j_up2]
    call ps
    xor ecx, ecx
.mac:
    lea rax, [join_bssid]
    movzx eax, byte [rax + rcx]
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
    lea rsi, [s_j_up3]
    call ps
    mov eax, [chan_num]
    call pdec
    lea rsi, [s_j_up4]
    call ps
    movzx eax, word [assoc_id]
    call pdec
    call pnl
    lea rsi, [s_j_time]
    call ps
    mov eax, [up_secs]
    call pdec
    lea rsi, [s_j_beacons]
    call ps
    mov eax, [ap_beacons]
    call pdec
    lea rsi, [s_j_data]
    call ps
    mov eax, [ap_data]
    call pdec
    call pnl
    lea rsi, [s_j_nulls]
    call ps
    mov eax, [nulls_sent]
    call pdec
    lea rsi, [s_j_nulls_ok]
    call ps
    mov eax, [tx_ok]
    sub eax, [ack_base]
    call pdec
    call pnl
    cmp byte [dhcp_state], DH_BOUND ; ---- IP ----
    je .bound
    lea rsi, [s_n_dhcp]
    call ps
    mov eax, [dhcp_discovers]
    call pdec
    cmp byte [dhcp_state], DH_REQUEST
    je .dh_offer
    mov rdi, ')'
    api PUTC
    jmp .dh_eol
.dh_offer:
    lea rsi, [s_n_offered]
    call ps
    mov eax, [offer_ip]
    call pip
.dh_eol:
    call pnl
    jmp .keys
.bound:
    lea rsi, [s_n_ip]
    call ps
    mov eax, [my_ip]
    call pip
    lea rsi, [s_n_mask]
    call ps
    mov eax, [my_mask]
    call pip
    lea rsi, [s_n_gw]
    call ps
    mov eax, [my_router]
    call pip
    lea rsi, [s_n_dns]
    call ps
    mov eax, [my_dns]
    call pip
    lea rsi, [s_n_lease]
    call ps
    mov eax, [my_lease]
    call pdec
    lea rsi, [s_n_secs]
    call ps
    call pnl
    lea rsi, [s_n_ping]             ; ---- ping ----
    call ps
    mov eax, [ping_ip]
    call pip
    cmp byte [arp_ok], 0
    jne .arp_done
    lea rsi, [s_n_arping]
    call ps
    mov eax, [arp_ip]
    call pip
    lea rsi, [s_n_arp_asked]
    call ps
    mov eax, [arp_asked]
    call pdec
    call pnl
    jmp .keys
.arp_done:
    lea rsi, [s_n_sent]
    call ps
    mov eax, [ping_sent]
    call pdec
    lea rsi, [s_n_got]
    call ps
    mov eax, [ping_got]
    call pdec
    cmp dword [ping_got], 0
    je .ping_eol
    lea rsi, [s_n_last]
    call ps
    mov eax, [ping_rtt]             ; 0.1 ms units
    xor edx, edx
    mov ecx, 10
    div ecx
    push rdx
    call pdec
    mov rdi, '.'
    api PUTC
    pop rax
    call pdec
    lea rsi, [s_n_ms_ttl]
    call ps
    movzx eax, byte [ping_ttl]
    call pdec
.ping_eol:
    call pnl
    lea rsi, [s_n_answered]
    call ps
    mov eax, [pings_answered]
    call pdec
    lea rsi, [s_n_arp_ans]
    call ps
    mov eax, [arp_answered]
    call pdec
    call pnl
.keys:
    lea rsi, [s_j_quit]
    jmp ps

; =============================================================================
;  Stage 6: IPv4 over the connection - DHCP, ARP, ping (ICMP echo)
;  Data frames to the access point: 802.11 header (to DS), LLC/SNAP, then
;  the Ethernet-type payload. IP addresses are kept in packet byte order.
; =============================================================================
ET_IP       equ 0x0008          ; ethertypes as they read from memory
ET_ARP      equ 0x0608
DH_START    equ 0               ; dhcp_state
DH_DISCOVER equ 1
DH_OFFERED  equ 2
DH_REQUEST  equ 3
DH_BOUND    equ 4

; RDI -> frame buffer for the next frame (two buffers, used in turn)
tx_buf:
    mov rdi, [tx_base]
    add rdi, TX_FRAME_OFF
    cmp byte [tx_slot], 0
    je .ret
    add rdi, TX_FRAME2_OFF - TX_FRAME_OFF
.ret:
    ret

; Data frame header to the access point: RSI = destination MAC, DX =
; ethertype -> RDI = payload
net_header:
    push rsi
    push rdx
    mov eax, 0x0108                 ; data, to the distribution system
    call join_header
    pop rdx
    pop rsi
    mov eax, [rsi]                  ; addr3: final destination
    mov [rdi - 8], eax
    mov ax, [rsi + 4]
    mov [rdi - 4], ax
    mov dword [rdi], 0x0003AAAA     ; LLC/SNAP: AA AA 03 00 00 00
    mov word [rdi + 4], 0
    mov [rdi + 6], dx
    add rdi, 8
    ret

; Internet checksum of ECX bytes at RSI -> AX (store as is)
csum:
    push rcx
    push rdx
    push rsi
    xor edx, edx
.l:
    cmp ecx, 2
    jb .odd
    movzx eax, word [rsi]
    add edx, eax
    add rsi, 2
    sub ecx, 2
    jmp .l
.odd:
    test ecx, ecx
    jz .fold
    movzx eax, byte [rsi]
    add edx, eax
.fold:
    mov eax, edx
    shr eax, 16
    and edx, 0xFFFF
    add edx, eax
    mov eax, edx
    shr eax, 16
    add eax, edx
    not eax
    pop rsi
    pop rdx
    pop rcx
    ret

; IPv4 header at RDI: AL = protocol, EDX = destination, ECX = payload length
ip_header:
    push rsi
    mov byte [rdi + 9], al
    mov word [rdi], 0x0045          ; version 4, 20-byte header
    lea eax, [ecx + 20]
    xchg al, ah
    mov [rdi + 2], ax               ; total length
    mov ax, [ip_id]
    inc word [ip_id]
    xchg al, ah
    mov [rdi + 4], ax
    mov word [rdi + 6], 0
    mov byte [rdi + 8], 64          ; time to live
    mov word [rdi + 10], 0
    mov eax, [my_ip]
    mov [rdi + 12], eax
    mov [rdi + 16], edx
    mov rsi, rdi
    push rcx
    mov ecx, 20
    call csum
    pop rcx
    mov [rdi + 10], ax
    add rdi, 20
    pop rsi
    ret

; ---- DHCP ----
send_dhcp:                      ; AL = 1 discover, 3 request
    push rbx
    mov bl, al
    lea rsi, [bcast_mac]
    mov dx, ET_IP
    call net_header
    mov eax, 17                     ; UDP, to 255.255.255.255
    mov edx, 0xFFFFFFFF
    mov ecx, 8 + 300
    call ip_header
    mov dword [rdi], 0x43004400     ; ports 68 -> 67
    mov word [rdi + 4], 0x3401      ; length 308 (big-endian)
    mov word [rdi + 6], 0           ; no checksum
    add rdi, 8
    push rdi
    xor eax, eax
    mov ecx, 300 / 4
    rep stosd
    pop rdi
    mov dword [rdi], 0x00060101     ; request, Ethernet, 6-byte addresses
    mov eax, [dhcp_xid]
    mov [rdi + 4], eax
    mov word [rdi + 10], 0x0080     ; flags: broadcast the answer
    mov eax, [caldata + 2]          ; client hardware address
    mov [rdi + 28], eax
    mov ax, [caldata + 6]
    mov [rdi + 32], ax
    mov dword [rdi + 236], 0x63538263   ; magic cookie
    lea rsi, [rdi + 240]            ; options
    mov byte [rsi], 53              ; message type
    mov byte [rsi + 1], 1
    mov [rsi + 2], bl
    mov byte [rsi + 3], 61          ; client identifier: 1 + MAC
    mov byte [rsi + 4], 7
    mov byte [rsi + 5], 1
    mov eax, [caldata + 2]
    mov [rsi + 6], eax
    mov ax, [caldata + 6]
    mov [rsi + 10], ax
    add rsi, 12
    cmp bl, 3
    jne .params
    mov byte [rsi], 50              ; requested address
    mov byte [rsi + 1], 4
    mov eax, [offer_ip]
    mov [rsi + 2], eax
    mov byte [rsi + 6], 54          ; the server that offered it
    mov byte [rsi + 7], 4
    mov eax, [dhcp_server]
    mov [rsi + 8], eax
    add rsi, 12
.params:
    mov dword [rsi], 0x03010437     ; 55: parameter list: mask, router,
    mov word [rsi + 4], 0x3306      ;  DNS, lease time
    mov dword [rsi + 6], 0x7361050C ; 12: host name "asmos"
    mov word [rsi + 10], 0x6F6D
    mov byte [rsi + 12], 0x73
    mov byte [rsi + 13], 0xFF       ; end
    add rdi, 300
    call join_send
    pop rbx
    ret

; RSI = BOOTP message, ECX = its length
dhcp_rx:
    cmp ecx, 240
    jb .ret
    cmp byte [rsi], 2               ; a reply
    jne .ret
    mov eax, [rsi + 4]
    cmp eax, [dhcp_xid]
    jne .ret
    cmp dword [rsi + 236], 0x63538263
    jne .ret
    push rbx
    push rdx
    push rdi
    lea rdi, [rsi + rcx]            ; end
    lea rbx, [rsi + 240]
    xor edx, edx                    ; message type
.opt:
    cmp rbx, rdi
    jae .opts_done
    movzx eax, byte [rbx]
    cmp eax, 255
    je .opts_done
    test eax, eax                   ; pad
    jnz .real
    inc rbx
    jmp .opt
.real:
    lea rcx, [rbx + 2]
    cmp rcx, rdi
    ja .opts_done
    movzx ecx, byte [rbx + 1]
    cmp eax, 53
    jne .o54
    mov dl, [rbx + 2]
.o54:
    cmp ecx, 4
    jb .next
    mov ecx, [rbx + 2]              ; first 4 bytes of the value
    cmp eax, 54
    jne .o1
    mov [rx_server], ecx
.o1:
    cmp eax, 1
    jne .o3
    mov [rx_mask], ecx
.o3:
    cmp eax, 3
    jne .o6
    mov [rx_router], ecx
.o6:
    cmp eax, 6
    jne .o51
    mov [rx_dns], ecx
.o51:
    cmp eax, 51
    jne .next
    bswap ecx
    mov [rx_lease], ecx
.next:
    movzx ecx, byte [rbx + 1]
    lea rbx, [rbx + rcx + 2]
    jmp .opt
.opts_done:
    cmp dl, 2                       ; offer
    jne .not_offer
    cmp byte [dhcp_state], DH_DISCOVER
    jne .done
    mov eax, [rsi + 16]             ; your address
    mov [offer_ip], eax
    mov eax, [rx_server]
    mov [dhcp_server], eax
    mov byte [dhcp_state], DH_OFFERED
    jmp .done
.not_offer:
    cmp dl, 5                       ; acknowledgement
    jne .not_ack
    cmp byte [dhcp_state], DH_REQUEST
    jne .done
    mov eax, [rsi + 16]
    mov [my_ip], eax
    mov eax, [rx_mask]
    mov [my_mask], eax
    mov eax, [rx_router]
    mov [my_router], eax
    mov eax, [rx_dns]
    mov [my_dns], eax
    mov eax, [rx_lease]
    mov [my_lease], eax
    mov byte [dhcp_state], DH_BOUND
    mov eax, [my_router]            ; ping the gateway to start with
    mov [ping_ip], eax
    jmp .done
.not_ack:
    cmp dl, 6                       ; refused: start again
    jne .done
    inc dword [dhcp_naks]
    mov byte [dhcp_state], DH_START
.done:
    pop rdi
    pop rdx
    pop rbx
.ret:
    ret

; ---- ARP ----
send_arp:                       ; AX = operation (0x0100 request, 0x0200
    push rbx                    ; reply), EDX = target IP, RBX = target MAC
    push rax
    push rdx
    lea rsi, [bcast_mac]
    cmp ax, 0x0100
    je .dest
    mov rsi, rbx
.dest:
    mov dx, ET_ARP
    call net_header
    pop rdx
    pop rax
    mov dword [rdi], 0x00080100     ; Ethernet, IPv4
    mov word [rdi + 4], 0x0406      ; 6-byte, 4-byte addresses
    mov [rdi + 6], ax
    mov eax, [caldata + 2]          ; sender: us
    mov [rdi + 8], eax
    mov ax, [caldata + 6]
    mov [rdi + 12], ax
    mov eax, [my_ip]
    mov [rdi + 14], eax
    xor eax, eax                    ; target
    mov [rdi + 18], eax
    mov [rdi + 22], ax
    cmp word [rdi + 6], 0x0100
    je .tmac
    mov eax, [rbx]
    mov [rdi + 18], eax
    mov ax, [rbx + 4]
    mov [rdi + 22], ax
.tmac:
    mov [rdi + 24], edx
    add rdi, 28
    call join_send
    pop rbx
    ret

arp_rx:                         ; RSI = ARP packet, ECX = length
    cmp ecx, 28
    jb .ret
    cmp dword [rsi], 0x00080100
    jne .ret
    cmp dword [my_ip], 0
    je .ret
    cmp word [rsi + 6], 0x0100      ; request for our address: answer it
    jne .reply
    mov eax, [rsi + 24]
    cmp eax, [my_ip]
    jne .ret
    push rbx
    push rdx
    lea rbx, [arp_peer]
    mov eax, [rsi + 8]
    mov [rbx], eax
    mov ax, [rsi + 12]
    mov [rbx + 4], ax
    mov edx, [rsi + 14]
    mov ax, 0x0200
    call send_arp
    inc dword [arp_answered]
    pop rdx
    pop rbx
    ret
.reply:
    cmp word [rsi + 6], 0x0200      ; the answer we asked for
    jne .ret
    mov eax, [rsi + 14]
    cmp eax, [arp_ip]
    jne .ret
    mov eax, [rsi + 8]
    mov [arp_mac], eax
    mov ax, [rsi + 12]
    mov [arp_mac + 4], ax
    mov byte [arp_ok], 1
.ret:
    ret

; ---- ICMP echo ----
send_ping:
    lea rsi, [arp_mac]
    mov dx, ET_IP
    call net_header
    mov eax, 1
    mov edx, [ping_ip]
    mov ecx, 8 + 32
    call ip_header
    mov dword [rdi], 0x00000008     ; echo request
    mov ax, [ping_id]
    mov [rdi + 4], ax
    inc word [ping_seq]
    mov ax, [ping_seq]
    xchg al, ah
    mov [rdi + 6], ax
    push rdi
    lea rsi, [ping_data]
    add rdi, 8
    mov ecx, 32
    rep movsb
    pop rdi
    mov rsi, rdi
    mov ecx, 40
    call csum
    mov [rdi + 2], ax
    add rdi, 40
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [ping_tsc], rax
    inc dword [ping_sent]
    jmp join_send

; RSI = IP packet, ECX = length (from the frame), RBX = source MAC
ip_rx:
    cmp ecx, 20
    jb .ret
    mov al, [rsi]
    mov ah, al
    shr ah, 4
    cmp ah, 4
    jne .ret
    and eax, 0x0F
    shl eax, 2                      ; header length
    movzx edx, word [rsi + 2]
    xchg dl, dh                     ; total length
    cmp edx, ecx
    ja .ret
    mov ecx, edx
    sub ecx, eax
    jb .ret
    push rsi
    mov dl, [rsi + 9]               ; protocol
    mov edi, [rsi + 16]             ; destination
    push rax
    mov al, [rsi + 8]
    mov [rx_ttl], al
    mov eax, [rsi + 12]
    mov [rx_src], eax
    pop rax
    add rsi, rax
    cmp dl, 17
    jne .not_udp
    cmp ecx, 8
    jb .done
    cmp word [rsi + 2], 0x4400      ; to port 68: DHCP
    jne .done
    sub ecx, 8
    add rsi, 8
    call dhcp_rx
    jmp .done
.not_udp:
    cmp dl, 1
    jne .done
    cmp edi, [my_ip]
    jne .done
    call icmp_rx
.done:
    pop rsi
.ret:
    ret

icmp_rx:                        ; RSI = ICMP message, ECX = length, RBX = MAC
    cmp ecx, 8
    jb .ret
    cmp byte [rsi], 0               ; echo reply to our ping?
    jne .request
    mov ax, [rsi + 4]
    cmp ax, [ping_id]
    jne .ret
    mov ax, [rsi + 6]
    xchg al, ah
    cmp ax, [ping_seq]
    jne .ret
    mov eax, [rx_src]
    cmp eax, [ping_ip]
    jne .ret
    rdtsc                           ; round trip in 0.1 ms
    shl rdx, 32
    or rax, rdx
    sub rax, [ping_tsc]
    imul rax, rax, 10
    xor edx, edx
    mov r8, [tsc_per_ms]
    test r8, r8
    jz .ret
    div r8
    mov [ping_rtt], eax
    mov al, [rx_ttl]
    mov [ping_ttl], al
    inc dword [ping_got]
    ret
.request:
    cmp byte [rsi], 8               ; someone pings us: answer
    jne .ret
    cmp ecx, 8 + 64
    ja .ret
    push rbx
    push rcx
    push rsi
    mov eax, [rx_src]
    mov [reply_ip], eax
    mov rsi, rbx
    mov dx, ET_IP
    call net_header
    mov eax, 1
    mov edx, [reply_ip]
    mov ecx, [rsp + 8]
    call ip_header
    mov rsi, [rsp]
    mov ecx, [rsp + 8]
    push rdi
    rep movsb
    pop rdi
    mov byte [rdi], 0               ; echo reply
    mov word [rdi + 2], 0
    mov rsi, rdi
    mov ecx, [rsp + 8]
    call csum
    mov [rdi + 2], ax
    add rdi, [rsp + 8]
    call join_send
    inc dword [pings_answered]
    pop rsi
    pop rcx
    pop rbx
.ret:
    ret

; A data frame from the access point. RSI = frame, ECX = length with FCS.
net_rx:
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
    movzx eax, byte [rsi + 1]
    and al, 0x43                    ; from DS only, not protected
    cmp al, 0x02
    jne .done
    test byte [rsi], 0x40           ; null (no data)
    jnz .done
    mov edx, 24                     ; header length (QoS data: 26)
    test byte [rsi], 0x80
    jz .hdr
    mov edx, 26
.hdr:
    test byte [rsi + 4], 1          ; to us, or broadcast/multicast
    jnz .addr_ok
    mov eax, [rsi + 4]
    cmp eax, [caldata + 2]
    jne .done
    mov ax, [rsi + 8]
    cmp ax, [caldata + 6]
    jne .done
.addr_ok:
    lea rbx, [rsi + 16]             ; source MAC (addr3)
    sub ecx, 4                      ; FCS
    sub ecx, edx
    jb .done
    add rsi, rdx
    sub ecx, 8
    jb .done
    cmp dword [rsi], 0x0003AAAA     ; LLC/SNAP
    jne .done
    mov ax, [rsi + 6]
    add rsi, 8
    cmp ax, ET_ARP
    jne .not_arp
    call arp_rx
    jmp .done
.not_arp:
    cmp ax, ET_IP
    jne .done
    call ip_rx
.done:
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
    ret

; Every 100 ms while connected: DHCP, then ARP for the next hop, then ping
net_tick:
    mov eax, [ticks]
    mov al, [dhcp_state]
    cmp al, DH_BOUND
    je .bound
    cmp al, DH_OFFERED
    jne .not_offered
    mov byte [dhcp_state], DH_REQUEST
    mov dword [dhcp_tries], 0
    jmp .send_request
.not_offered:
    mov eax, [ticks]                ; resend every 2 s
    sub eax, [dhcp_last]
    cmp eax, 20
    jb .ret
    cmp byte [dhcp_state], DH_REQUEST
    jne .discover
    inc dword [dhcp_tries]
    cmp dword [dhcp_tries], 4
    jb .send_request
    mov byte [dhcp_state], DH_START
.discover:
    mov byte [dhcp_state], DH_DISCOVER
    inc dword [dhcp_discovers]
    mov eax, [ticks]
    mov [dhcp_last], eax
    mov al, 1
    jmp send_dhcp
.send_request:
    mov eax, [ticks]
    mov [dhcp_last], eax
    mov al, 3
    jmp send_dhcp
.bound:
    mov eax, [ping_ip]              ; next hop: on our subnet, or the gateway
    xor eax, [my_ip]
    and eax, [my_mask]
    mov edx, [ping_ip]
    jz .hop
    mov edx, [my_router]
.hop:
    cmp edx, [arp_ip]
    je .same_hop
    mov [arp_ip], edx
    mov byte [arp_ok], 0
    mov dword [arp_last], -100
.same_hop:
    cmp byte [arp_ok], 0
    jne .ping
    mov eax, [ticks]                ; ask every second
    sub eax, [arp_last]
    cmp eax, 10
    jb .ret
    mov eax, [ticks]
    mov [arp_last], eax
    inc dword [arp_asked]
    mov ax, 0x0100
    mov edx, [arp_ip]
    jmp send_arp
.ping:
    mov eax, [ticks]                ; one ping a second
    sub eax, [ping_last]
    cmp eax, 10
    jb .ret
    mov eax, [ticks]
    mov [ping_last], eax
    jmp send_ping
.ret:
    ret

; "a.b.c.d" for EAX (packet byte order)
pip:
    push rax
    push rcx
    mov ecx, 4
.l:
    push rax
    movzx eax, al
    call pdec
    pop rax
    shr eax, 8
    dec ecx
    jz .done
    push rax
    mov rdi, '.'
    api PUTC
    pop rax
    jmp .l
.done:
    pop rcx
    pop rax
    ret

; Read an IPv4 address from the keyboard -> EAX, CF=1 if cancelled/invalid
read_ip:
    push rbx
    push rcx
    push rdx
    lea rsi, [s_n_prompt]
    call ps
    xor ebx, ebx                    ; address so far
    xor ecx, ecx                    ; octets done
    xor edx, edx                    ; current octet
    mov byte [ip_digits], 0
.key:
    api GETKEY
    cmp eax, 10
    je .enter
    cmp eax, 27
    je .bad
    cmp eax, '.'
    je .dot
    cmp eax, '0'
    jb .key
    cmp eax, '9'
    ja .key
    mov rdi, rax
    api PUTC
    imul edx, edx, 10
    sub eax, '0'
    add edx, eax
    inc byte [ip_digits]
    cmp edx, 255
    ja .bad
    jmp .key
.dot:
    cmp byte [ip_digits], 0
    je .key
    cmp ecx, 3
    jae .key
    mov rdi, '.'
    api PUTC
    call .store
    inc ecx
    xor edx, edx
    mov byte [ip_digits], 0
    jmp .key
.enter:
    cmp ecx, 3
    jne .bad
    cmp byte [ip_digits], 0
    je .bad
    call .store
    call pnl
    mov eax, ebx
    clc
    jmp .ret
.bad:
    call pnl
    stc
.ret:
    pop rdx
    pop rcx
    pop rbx
    ret
.store:                         ; octet EDX at position ECX
    push rcx
    shl ecx, 3
    shl edx, cl
    or ebx, edx
    pop rcx
    ret

probe_allowed_any:              ; CF=1 if transmitting is switched off
    cmp byte [probing], 0
    je .no
    clc
    ret
.no:
    stc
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
    lea r12, [st_frame4]        ; WPA2/WPA3 network on channel 36
    call handle_frame
    lea r12, [st_frame5]        ; WPA network, privacy bit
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
    ; 5 GHz: synthesizer value and attenuation interpolation
    mov dword [freq], 5180
    mov byte [is5g], 1          ; (set_channel's arithmetic)
    mov eax, [freq]
    shl eax, 15
    xor edx, edx
    mov ecx, 15
    div ecx
    shr eax, 1
    lea rsi, [st_chansel5]
    call ps
    call pdec
    call pnl
    mov byte [caldata + EXT2_XATTEN_DB_LOW], 10
    mov byte [caldata + EEP_MODAL_5G + M_XATTEN_DB], 20
    mov byte [caldata + EXT2_XATTEN_DB_HIGH], 30
    lea rsi, [st_atten]
    call ps
    lea rbx, [st_atten_freqs]
.atten:
    movzx eax, word [rbx]
    test eax, eax
    jz .atten_done
    mov [freq], eax
    call set_band
    xor ecx, ecx
    xor edx, edx
    call atten_get
    call pdec
    mov rdi, ' '
    api PUTC
    add rbx, 2
    jmp .atten
.atten_done:
    call pnl
    mov byte [caldata + EEP_OPFLAGS], 3
    call build_channels
    lea rsi, [st_chans]
    call ps
    lea rbx, [chan_list]
    xor eax, eax
.count:
    cmp word [rbx + rax * 4], 0
    je .counted
    inc eax
    jmp .count
.counted:
    call pdec
    call show_bands
    call pnl
    call show_networks
    ; transmit power values per template and frequency:
    ; "template: freq cck/ofdm corr0/corr1/therm/slope ..."
    mov r13d, 2
.tp_tmpl:
    mov eax, r13d
    cmp eax, 7                  ; 7: template 4 with synthetic calibration
    jb .tp_load
    mov eax, 4
.tp_load:
    call load_template
    cmp r13d, 7
    jb .tp_loaded
    lea rsi, [st_cal_patches]
.tp_patch:
    movzx eax, word [rsi]
    cmp eax, 0xFFFF
    je .tp_loaded
    movzx ecx, byte [rsi + 2]
    lea rdi, [caldata]
    mov [rdi + rax], cl
    add rsi, 3
    jmp .tp_patch
.tp_loaded:
    mov eax, r13d
    call pdec
    mov rdi, ':'
    api PUTC
    lea rbx, [st_tp_freqs]
.tp_freq:
    movzx eax, word [rbx]
    test eax, eax
    jz .tp_next
    mov [freq], eax
    push rbx
    call set_band
    call target_powers
    mov ebx, [freq]
    call cal_values
    pop rbx
    mov rdi, ' '
    api PUTC
    mov eax, [pwr_cck]
    call pdec
    mov rdi, '/'
    api PUTC
    mov eax, [pwr_ofdm]
    call pdec
    mov rdi, ' '
    api PUTC
    movsx rax, dword [corr0]
    call psdec
    mov rdi, '/'
    api PUTC
    movsx rax, dword [corr1]
    call psdec
    mov rdi, '/'
    api PUTC
    movsx rax, dword [therm_cal]
    call psdec
    mov rdi, '/'
    api PUTC
    movsx rax, dword [temp_slope]
    call psdec
    add rbx, 2
    lea rax, [st_tp_freqs + 10]     ; second line after 5 frequencies
    cmp rbx, rax
    jne .tp_freq
    call pnl
    mov rdi, ' '
    api PUTC
    api PUTC
    jmp .tp_freq
.tp_next:
    call pnl
    inc r13d
    cmp r13d, 7
    jbe .tp_tmpl
    ; a probe request built into fake memory: descriptor words and frame
    mov rdi, 0x20000            ; registers stand-in
    api ALLOC_DMA
    mov [bar0], rax
    mov rdi, 4096
    api ALLOC_DMA
    mov [tx_base], rax
    mov byte [probing], 1
    mov dword [freq], 2412
    mov dword [chan_num], 1
    call set_band
    mov dword [pwr_cck], 28
    mov dword [caldata + 2], 0x44332211
    mov word [caldata + 6], 0x6655
    call send_probe
    lea rsi, [st_desc]
    call ps
    mov rbx, [tx_base]
    xor r12d, r12d
.st_desc:
    mov eax, [rbx + r12 * 4]
    mov ecx, 8
    call phex
    mov rdi, ' '
    api PUTC
    inc r12d
    cmp r12d, 10
    jne .st_d1
    call pnl
    mov rdi, ' '
    api PUTC
    api PUTC
.st_d1:
    cmp r12d, 20
    jb .st_desc
    call pnl
    lea rsi, [st_frame]
    call ps
    xor r12d, r12d
.st_fr:
    mov rax, [last_frame]
    movzx eax, byte [rax + r12]
    mov ecx, 2
    call phex
    inc r12d
    cmp r12d, 42
    jb .st_fr
    call pnl
    mov rax, [bar0]             ; what was handed to queue 1
    mov eax, [rax + AR_QTXDP_1]
    sub eax, ebx
    lea rsi, [st_qtxdp]
    call ps
    call pdec
    call pnl
    ; joining: the frames we send, then the access point's replies
    mov dword [join_bssid], 0x00000002
    mov word [join_bssid + 4], 0x3600
    mov dword [join_ssid], 'Test'
    mov word [join_ssid + 4], 'AP'
    mov byte [join_ssid_len], 6
    call send_auth
    lea rsi, [st_auth]
    call ps
    mov r13d, 30
    call st_dump
    call send_assoc
    lea rsi, [st_assoc]
    call ps
    mov r13d, 52
    call st_dump
    mov byte [join_state], JS_AUTH
    lea r12, [st_auth_resp]
    call handle_frame
    lea r12, [st_assoc_resp]
    call handle_frame
    lea r12, [st_deauth]
    call handle_frame
    lea rsi, [st_join]
    call ps
    movzx eax, byte [got_auth]
    call pdec
    mov rdi, '/'
    api PUTC
    movzx eax, word [auth_status]
    call pdec
    mov rdi, ' '
    api PUTC
    movzx eax, byte [got_assoc]
    call pdec
    mov rdi, '/'
    api PUTC
    movzx eax, word [assoc_status]
    call pdec
    mov rdi, '/'
    api PUTC
    movzx eax, word [assoc_id]
    call pdec
    mov rdi, ' '
    api PUTC
    movzx eax, byte [got_kick]
    call pdec
    mov rdi, '/'
    api PUTC
    movzx eax, word [kick_reason]
    call pdec
    call pnl
    ; ---- network: our packets against independently built ones ----
    mov byte [join_state], JS_UP
    mov byte [got_kick], 0
    mov dword [tx_seq], 0x10
    mov word [ip_id], 0
    mov dword [dhcp_xid], 0x78563412
    mov word [ping_id], 0xEFBE
    mov word [ping_seq], 0
    mov qword [tsc_per_ms], 1000
    mov dword [ticks], 1000
    mov dword [ping_last], -100
    mov dword [my_ip], 0
    mov byte [dhcp_state], DH_DISCOVER
    xor r13d, r13d                  ; expected packet number
    mov al, 1
    call send_dhcp
    call st_cmp
    lea r12, [st_rx_offer]
    call handle_frame
    call net_tick                   ; offered -> request
    call st_cmp
    lea r12, [st_rx_ack]
    call handle_frame
    call net_tick                   ; bound -> ARP for the gateway
    call st_cmp
    lea r12, [st_rx_arp_gw]
    call handle_frame
    call net_tick                   ; -> ping
    call st_cmp
    lea r12, [st_rx_echo]
    call handle_frame
    lea r12, [st_rx_arp_ask]        ; -> our ARP reply
    call handle_frame
    call st_cmp
    lea r12, [st_rx_ping_us]        ; -> our echo reply
    call handle_frame
    call st_cmp
    lea rsi, [st_net]
    call ps
    mov eax, [my_ip]
    call pip
    mov rdi, ' '
    api PUTC
    mov eax, [my_mask]
    call pip
    mov rdi, ' '
    api PUTC
    mov eax, [my_router]
    call pip
    mov rdi, ' '
    api PUTC
    mov eax, [my_dns]
    call pip
    mov rdi, ' '
    api PUTC
    mov eax, [my_lease]
    call pdec
    lea rsi, [st_net2]
    call ps
    movzx eax, byte [arp_ok]
    call pdec
    mov rdi, ' '
    api PUTC
    lea rax, [arp_mac]
    mov eax, [rax]
    mov ecx, 8
    call phex
    lea rsi, [st_net3]
    call ps
    mov eax, [ping_got]
    call pdec
    mov rdi, '/'
    api PUTC
    movzx eax, byte [ping_ttl]
    call pdec
    call pnl
    xor eax, eax
    ret

; Compare the last frame sent with expected packet R13D, print the result
st_cmp:
    lea rsi, [st_cmp_s]
    call ps
    mov eax, r13d
    call pdec
    mov rdi, ':'
    api PUTC
    lea rax, [st_exp_list]
    mov rsi, [rax + r13 * 8]
    lea rax, [$$]
    add rsi, rax
    inc r13d
    mov ecx, [rsi]                  ; expected length
    add rsi, 4
    cmp ecx, [last_len]
    jne .len
    mov rdi, [last_frame]
    xor edx, edx
.l:
    cmp edx, ecx
    jae .ok
    mov al, [rsi + rdx]
    cmp al, [rdi + rdx]
    jne .diff
    inc edx
    jmp .l
.ok:
    lea rsi, [st_ok]
    jmp ps
.len:
    lea rsi, [st_badlen]
    call ps
    mov eax, [last_len]
    jmp pdec
.diff:
    push rdx
    lea rsi, [st_diff]
    call ps
    pop rax
    jmp pdec

st_cmp_s    db ' #', 0
st_ok       db 'OK', 0
st_badlen   db 'LENGTH ', 0
st_diff     db 'DIFF@', 0
st_net      db 10, '  ip/mask/gw/dns/lease: ', 0
st_net2     db '  arp ', 0
st_net3     db '  ping got/ttl ', 0
%include "net_selftest.inc"

st_dump:                        ; R13D bytes of the last frame sent, in hex
    mov rbx, [last_frame]
    xor r12d, r12d
.l:
    movzx eax, byte [rbx + r12]
    mov ecx, 2
    call phex
    inc r12d
    cmp r12d, r13d
    jb .l
    jmp pnl

st_auth     db '  auth: ', 0
st_assoc    db '  assoc: ', 0
st_join     db '  auth got/status, assoc got/status/AID, deauth got/reason: ', 0
align 8
st_auth_resp:                   ; authentication, transaction 2, success
    dd 0x168C0000, 0, 24 + 6 + 4, 0, 0, 0x30000000
    dd 0, 0, 0, 0, 0, 3
    db 0xB0, 0, 0x3A, 0x01, 0x11,0x22,0x33,0x44,0x55,0x66, 0x02,0,0,0,0,0x36
    db 0x02,0,0,0,0,0x36, 0x10, 0
    db 0, 0, 2, 0, 0, 0
    db 0, 0, 0, 0
align 8
st_assoc_resp:                  ; association response, success, AID 5
    dd 0x168C0000, 0, 24 + 6 + 10 + 4, 0, 0, 0x30000000
    dd 0, 0, 0, 0, 0, 3
    db 0x10, 0, 0x3A, 0x01, 0x11,0x22,0x33,0x44,0x55,0x66, 0x02,0,0,0,0,0x36
    db 0x02,0,0,0,0,0x36, 0x20, 0
    db 0x01, 0x04, 0, 0, 0x05, 0xC0
    db 1, 8, 0x82, 0x84, 0x8B, 0x96, 0x0C, 0x12, 0x18, 0x24
    db 0, 0, 0, 0
align 8
st_deauth:                      ; deauthentication, reason 4
    dd 0x168C0000, 0, 24 + 2 + 4, 0, 0, 0x30000000
    dd 0, 0, 0, 0, 0, 3
    db 0xC0, 0, 0x3A, 0x01, 0x11,0x22,0x33,0x44,0x55,0x66, 0x02,0,0,0,0,0x36
    db 0x02,0,0,0,0,0x36, 0x30, 0
    db 4, 0
    db 0, 0, 0, 0

st_desc     db '  desc: ', 0
st_frame    db '  frame: ', 0
st_qtxdp    db '  QTXDP(1) - descriptor = ', 0

st_tp_freqs dw 2412, 2442, 2472, 5180, 5240, 5320, 5500, 5785, 5825, 0
st_cal_patches:
    dw 214
    db 26
    dw 218
    db 31
    dw 222
    db 35
    dw 206
    db 28
    dw 210
    db 33
    dw 679
    db 18
    dw 683
    db 20
    dw 687
    db 22
    dw 691
    db 24
    dw 695
    db 26
    dw 699
    db 28
    dw 703
    db 30
    dw 707
    db 32
    dw 141
    db 251
    dw 143
    db 100
    dw 147
    db 254
    dw 149
    db 105
    dw 153
    db 1
    dw 155
    db 110
    dw 511
    db 3
    dw 513
    db 90
    dw 517
    db 1
    dw 519
    db 93
    dw 523
    db 255
    dw 525
    db 96
    dw 529
    db 253
    dw 531
    db 99
    dw 535
    db 251
    dw 537
    db 102
    dw 541
    db 249
    dw 543
    db 105
    dw 547
    db 247
    dw 549
    db 108
    dw 553
    db 245
    dw 555
    db 111
    dw 159
    db 2
    dw 161
    db 100
    dw 165
    db 5
    dw 167
    db 105
    dw 171
    db 8
    dw 173
    db 110
    dw 559
    db 8
    dw 561
    db 90
    dw 565
    db 6
    dw 567
    db 93
    dw 571
    db 4
    dw 573
    db 96
    dw 577
    db 2
    dw 579
    db 99
    dw 583
    db 0
    dw 585
    db 102
    dw 589
    db 254
    dw 591
    db 105
    dw 595
    db 252
    dw 597
    db 108
    dw 601
    db 250
    dw 603
    db 111
    dw 0xFFFF
st_chansel5 db '  CHANSEL_5G(5180)/2: ', 0
st_atten    db '  xatten 10/20/30 at 5000 5180 5300 5500 5600 5785 5825: ', 0
st_chans    db '  channels: ', 0
st_atten_freqs dw 5000, 5180, 5300, 5500, 5600, 5785, 5825, 0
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
st_frame4:                      ; beacon "Home5G", privacy, RSN PSK+SAE, HT op ch 36
    dd 0x168C0000, 0, 24 + 12 + 8 + 26 + 3 + 4, 0, 0, 0x30000000
    dd 0, 0, 0, 0, 0, 3
    db 0x80, 0x00, 0, 0, 0xFF,0xFF,0xFF,0xFF,0xFF,0xFF, 0x02,0x00,0x00,0x00,0x00,0x36
    db 0x02,0x00,0x00,0x00,0x00,0x36, 0, 0
    db 0,0,0,0,0,0,0,0, 0x64,0, 0x11,0x04
    db 0, 6, 'Home5G'
    db 48, 24, 1,0, 0,0x0F,0xAC,4, 1,0, 0,0x0F,0xAC,4, 2,0, 0,0x0F,0xAC,2, 0,0x0F,0xAC,8, 0x80,0
    db 61, 1, 36
    db 0, 0, 0, 0
align 8
st_frame5:                      ; beacon "OldWPA", privacy, WPA vendor element
    dd 0x168C0000, 0, 24 + 12 + 8 + 6 + 3 + 4, 0, 0, 0x10000000
    dd 0, 0, 0, 0, 0, 3
    db 0x80, 0x00, 0, 0, 0xFF,0xFF,0xFF,0xFF,0xFF,0xFF, 0x02,0x00,0x00,0x00,0x00,0x77
    db 0x02,0x00,0x00,0x00,0x00,0x77, 0, 0
    db 0,0,0,0,0,0,0,0, 0x64,0, 0x11,0x04
    db 0, 6, 'OldWPA'
    db 221, 4, 0x00,0x50,0xF2,0x01
    db 3, 1, 11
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
    call page_check             ; screen full: wait before writing more
    push rdi
    mov rdi, rsi
    api PUTS
    pop rdi
    jmp count_lines

pnl:
    call page_check
    push rdi
    mov rdi, 10
    api PUTC
    pop rdi
    inc dword [lines]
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
s_title     db 'AR9462 wireless adapter - stage 6: join, DHCP and ping (v10)', 0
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
s_net_head  db '    SSID', 29 dup (' '), ' Ch  Signal    Security BSSID', 10, 0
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
s_more_nets1 db '    ... and ', 0
s_more_nets2 db ' more (press q to stop and see them all)', 0
s_page      db '-- more: press a key (q to quit) --', 0
s_live_sweep db '  Sweep ', 0
s_live_chan db ', channel ', 0
s_live_mhz  db ' MHz), ', 0
s_live_frames db ' frames, ', 0
s_live_nets db ' networks', 0
s_live_probes db ', probes sent ', 0
s_live_conf1 db ' (', 0
s_live_conf2 db ' transmitted)', 0
s_live_replies db ', replies ', 0
s_live_q    db ' - press q to stop', 10, 0
s_live_fail1 db '  ', 0
s_live_fail2 db ' channel resets failed (last: ', 0
s_final     db 'AR9462 wireless adapter - scan results', 0
s_sweeps    db '  Sweeps: ', 0
s_bands     db ', bands: ', 0
s_band_2    db '2.4 GHz', 0
s_band_5    db '5 GHz', 0
s_band_and  db ' + ', 0
w_test      db 'test', 0
w_passive   db 'passive', 0
w_join      db 'join', 0
s_j_usage   db '  usage: run wifi.bin join NETWORK-NAME   (an open network)', 10, 0
s_j_looking db '  Looking for "', 0
s_j_quote_dots db '" on every channel...', 0
s_j_notfound db '  Not found. Is it on, and is the name exact (capitals count)?', 0
s_j_secured db '  That network needs a password (WPA). Stage 5 can only join open networks.', 0
s_j_auth    db '  Authenticating: request sent, ', 0
s_j_assoc   db '  Associating: request sent, ', 0
s_j_acked   db 'acknowledged by the access point', 0
s_j_noack   db 'NOT acknowledged', 0
s_j_noreply db ', no reply', 0
s_j_reply   db ', reply: ', 0
s_j_success db 'success', 0
s_j_refused db 'refused, status ', 0
s_j_aid     db ', association ID ', 0
s_j_connected db '  Connected!', 0
s_j_failed  db '  Could not join the network.', 0
s_j_kicked  db '  The access point disconnected us (deauthentication).', 0
s_j_disassoc db '  The access point disconnected us (disassociation).', 0
s_j_reason  db '  Reason code ', 0
s_j_left    db '  Disconnected (sent deauthentication to the access point).', 0
s_j_up1     db '  Connected to "', 0
s_j_up2     db '" at ', 0
s_j_up3     db ', channel ', 0
s_j_up4     db ', association ID ', 0
s_j_time    db '  Connected for ', 0
s_j_beacons db ' s; from the access point: beacons ', 0
s_j_data    db ', data frames ', 0
s_j_nulls   db '  Keep-alive frames sent ', 0
s_j_nulls_ok db '; frames acknowledged by the access point ', 0
s_j_quit    db '  Press p to ping another address, q to disconnect.', 10, 0
s_n_dhcp    db '  DHCP: asking for an address (requests ', 0
s_n_offered db '), offered ', 0
s_n_ip      db '  IP address ', 0
s_n_mask    db ', mask ', 0
s_n_gw      db ', gateway ', 0
s_n_dns     db ', DNS ', 0
s_n_lease   db ', lease ', 0
s_n_secs    db ' s', 0
s_n_ping    db '  Ping ', 0
s_n_arping  db ': finding the hardware address of ', 0
s_n_arp_asked db ' (ARP requests ', 0
s_n_sent    db ': sent ', 0
s_n_got     db ', replies ', 0
s_n_last    db ', last ', 0
s_n_ms_ttl  db ' ms, TTL ', 0
s_n_answered db '  Pings to us answered ', 0
s_n_arp_ans db ', ARP requests for us answered ', 0
s_n_prompt  db '  Address to ping (Enter = go, Esc = cancel): ', 0
bcast_mac   db 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
ping_data   db 'abcdefghijklmnopqrstuvwabcdefghi'
s_st_1      db ' (unspecified failure)', 0
s_st_13     db ' (authentication method not supported)', 0
s_st_17     db ' (access point is full)', 0
s_st_18     db ' (our data rates are not supported)', 0
s_rs_2      db ' (authentication no longer valid)', 0
s_rs_3      db ' (station leaving)', 0
s_rs_4      db ' (inactivity)', 0
s_rs_6      db ' (frame from an unauthenticated station)', 0
s_rs_7      db ' (frame from an unassociated station)', 0
s_step_power db 'transmit power setup (card stopped answering)', 0
s_replied   db '  * ', 0
s_legend    db '  * = answered our probe request (the transmitter works)', 10, 0
s_txpwr     db '    TX power: ', 0
s_cck       db 'CCK ', 0
s_comma_ofdm db ' dBm, OFDM ', 0
s_ofdm      db 'OFDM ', 0
s_half      db '.5', 0
s_tx_sent   db '    Probe requests: sent ', 0
s_tx_ok     db ', transmitted ', 0
s_tx_fail   db ', failed ', 0
s_tx_replies db '; replies to us ', 0
s_tx_status db ' (last status ', 0
rates_2g    db 1, 8, 0x82, 0x84, 0x8B, 0x96, 0x0C, 0x12, 0x18, 0x24
            db 50, 4, 0x30, 0x48, 0x60, 0x6C
rates_2g_len equ $ - rates_2g
rates_5g    db 1, 8, 0x8C, 0x12, 0x98, 0x24, 0xB0, 0x48, 0x60, 0x6C
rates_5g_len equ $ - rates_5g
sec_names:                      ; 16 bytes each, by SEC_* code
    db 'Open     ', 0, 0, 0, 0, 0, 0, 0
    db 'WEP      ', 0, 0, 0, 0, 0, 0, 0
    db 'WPA      ', 0, 0, 0, 0, 0, 0, 0
    db 'WPA2     ', 0, 0, 0, 0, 0, 0, 0
    db 'WPA3     ', 0, 0, 0, 0, 0, 0, 0
    db 'WPA2/3   ', 0, 0, 0, 0, 0, 0, 0
chans_5g:                       ; UNII-1, UNII-2, UNII-2e, UNII-3 (20 MHz)
    db 36, 40, 44, 48, 52, 56, 60, 64
    db 100, 104, 108, 112, 116, 120, 124, 128, 132, 136, 140
    db 149, 153, 157, 161, 165, 0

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
align 8
args        dq 0
modal_ptr   dq 0
page_rows   dd 24
lines       dd 0
sweep       dd 0
dwell_ms    dd LISTEN_MS
resets_failed dd 0
bands       dd 0
paging      db 1
quit        db 0
scanning    db 0
rx_on       db 0
is5g        db 0
sec_flags   db 0
sec_code    db 0
probing     db 0
pci_owned   db 0
reply_flag  db 0
join_state  db 0
got_auth    db 0
got_assoc   db 0
got_kick    db 0
kick_type   db 0
join_ssid_len db 0
join_ssid   times 33 db 0
align 4
auth_status dw 0
assoc_status dw 0
assoc_id    dw 0
kick_reason dw 0
join_bssid  times 8 db 0
tx_slot     db 0
key_hit     db 0
dhcp_state  db 0
arp_ok      db 0
rx_ttl      db 0
ping_ttl    db 0
ip_digits   db 0
align 8
last_frame  dq 0
last_len    dd 0
align 8
tsc_per_ms  dq 0
ping_tsc    dq 0
ticks       dd 0
ip_id       dw 0
ping_id     dw 0
ping_seq    dw 0
align 4
dhcp_xid    dd 0
dhcp_last   dd 0
dhcp_tries  dd 0
dhcp_discovers dd 0
dhcp_naks   dd 0
dhcp_server dd 0
offer_ip    dd 0
rx_server   dd 0
rx_mask     dd 0
rx_router   dd 0
rx_dns      dd 0
rx_lease    dd 0
rx_src      dd 0
my_ip       dd 0
my_mask     dd 0
my_router   dd 0
my_dns      dd 0
my_lease    dd 0
arp_ip      dd 0
arp_last    dd 0
arp_asked   dd 0
arp_answered dd 0
arp_mac     times 8 db 0
arp_peer    times 8 db 0
ping_ip     dd 0
ping_last   dd 0
ping_sent   dd 0
ping_got    dd 0
ping_rtt    dd 0
reply_ip    dd 0
pings_answered dd 0
ap_beacons  dd 0
ap_data     dd 0
up_secs     dd 0
nulls_sent  dd 0
ack_base    dd 0
align 8
tx_base     dq 0
txs_tail    dd 0
tx_seq      dd 0
probes_sent dd 0
tx_ok       dd 0
tx_fail     dd 0
last_txs3   dd 0
replies     dd 0
pwr_cck     dd 0
pwr_ofdm    dd 0
therm_cal   dd 0
corr0       dd 0
corr1       dd 0
temp_slope  dd 0
pi_f        times 8 dd 0
pi_v        times 8 dd 0
align 8
chan_list   times (13 + 24 + 1) * 4 db 0
order       times MAX_NETS db 0
align 8
nets        times MAX_NETS * NET_SIZE db 0
