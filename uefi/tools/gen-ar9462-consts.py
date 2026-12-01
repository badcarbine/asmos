#!/usr/bin/env python3
"""Generate ar9462_regs.inc and ar9300_templates.inc from Linux ath9k sources.

usage: gen-ar9462-consts.py ATH9K_SOURCE_DIR OUTPUT_DIR

ATH9K_SOURCE_DIR must contain the ath9k headers (reg.h, phy.h, ar9003_phy.h,
reg_mci.h, eeprom.h, ar9003_eeprom.h, ar9003_eeprom.c) and, in its parent
directory, the shared ath/reg.h saved as reg.h. Needs gcc.

1. Register addresses and fields listed in ar9462-register-names.txt are
   evaluated by compiling the headers against a stand-in AR9462 rev 2.0
   device, so chip-dependent macros resolve exactly as in the driver.
2. The AR9300-family calibration templates are compiled from
   ar9003_eeprom.c and dumped as bytes, with the offsets of the fields
   wifi.asm uses.
"""
import os, re, subprocess, sys, tempfile

src, outdir = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
here = os.path.dirname(os.path.abspath(__file__))
LICENSE = '''; Values derived from the Linux ath9k driver headers - do not edit.
; Copyright (c) 2008-2011 Atheros Communications Inc.
; Permission to use, copy, modify, and/or distribute this software for any
; purpose with or without fee is hereby granted, provided that the above
; copyright notice and this permission notice appear in all copies.
; THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES.
'''
STUBS = '''#include <stdio.h>
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
typedef uint8_t u8; typedef uint16_t u16; typedef uint32_t u32; typedef uint64_t u64;
typedef int8_t s8; typedef int16_t s16; typedef int32_t s32;
typedef uint16_t __le16; typedef uint32_t __le32;
#define __packed __attribute__((packed))
#define cpu_to_le16(x) (x)
#define cpu_to_le32(x) (x)
#define BIT(n) (1U<<(n))
#define BIT_ULL(n) (1ULL<<(n))
/* ath9k only defines the AR9462/AR9485/AR9565 checks (AR_SREV_9462() etc.)
   when built for PC cards; without this they are hard-wired to 0 and every
   AR9462-specific register address silently falls back to another chip's. */
#define CONFIG_ATH9K_PCOEM 1
'''

def run_c(code, name):
    with tempfile.TemporaryDirectory() as d:
        c, exe = os.path.join(d, name + '.c'), os.path.join(d, name)
        open(c, 'w').write(code)
        subprocess.run(['gcc', '-w', '-I', src, '-I', os.path.dirname(src), '-o', exe, c], check=True)
        return subprocess.run([exe], check=True, capture_output=True, text=True, cwd=d).stdout

# ---- registers ----
names = open(os.path.join(here, 'ar9462-register-names.txt')).read().split()
code = STUBS + '''struct ath_hw { struct { u32 macVersion; u16 macRev; u32 devid; u16 subsysid; u32 phyRev; } hw_version; bool is_clk_25mhz; int opmode; };
#include "reg.h"
#include "phy.h"
#include "ar9003_phy.h"
#include "reg_mci.h"
int main(void) { struct ath_hw H = {0}; struct ath_hw *ah = &H;
H.hw_version.macVersion = AR_SREV_VERSION_9462; H.hw_version.macRev = AR_SREV_REVISION_9462_20;
'''
for n in names:
    label = re.sub(r'\((\w+)\)', lambda m: '' if m.group(1) == 'ah' else '_' + m.group(1), n)
    code += f'printf("{label:44} equ 0x%08X\\n", (unsigned)({n}));\n'
code += 'return 0; }\n'
regs = run_c(code, 'regs')
open(os.path.join(outdir, 'ar9462_regs.inc'), 'w').write(
    LICENSE + '; AR9462 rev 2.0 register addresses and fields\n' + regs)

# ---- calibration templates ----
eeprom_h = open(os.path.join(src, 'eeprom.h')).read().splitlines()
defined, defs = set(), []
for l in eeprom_h:              # constants and parameterised macros (FREQ2FBIN)
    m = re.match(r'#define\s+(\w+)(\([^)]*\))?\s+(.+)$', l)
    if m and '\\' not in l and not re.search(r'\bah\b|_ah', m.group(3)) and m.group(1) not in defined:
        defs.append(l); defined.add(m.group(1))
ar_h = open(os.path.join(src, 'ar9003_eeprom.h')).read()
ar_h = ar_h[ar_h.index('#define AR9300_'):]
ar_h = '\n'.join(l for l in ar_h.splitlines() if not l.startswith('#include') and not l.startswith('#endif'))
ar_c = open(os.path.join(src, 'ar9003_eeprom.c')).read()
start = ar_c.index('static const struct ar9300_eeprom ar9300_default')
end = ar_c.index('static const struct ar9300_eeprom *ar9300_eep_templates')
fields = {
 'EEP_TXRXMASK': 'baseEepHeader.txrxMask', 'EEP_FEATURE': 'baseEepHeader.featureEnable',
 'EEP_MISC': 'baseEepHeader.miscConfiguration', 'EEP_TXRXGAIN': 'baseEepHeader.txrxgain',
 'EEP_SWREG': 'baseEepHeader.swreg', 'EEP_TUNING': 'baseEepHeader.params_for_tuning_caps',
 'EEP_ANT_COMMON': 'modalHeader2G.antCtrlCommon', 'EEP_ANT_COMMON2': 'modalHeader2G.antCtrlCommon2',
 'EEP_ANT_CHAIN': 'modalHeader2G.antCtrlChain', 'EEP_XATTEN_DB': 'modalHeader2G.xatten1DB',
 'EEP_XATTEN_MARGIN': 'modalHeader2G.xatten1Margin', 'EEP_XPA_BIAS': 'modalHeader2G.xpaBiasLvl',
 'EEP_TXEND_XPA_OFF': 'modalHeader2G.txEndToXpaOff', 'EEP_SWITCH_SPDT': 'modalHeader2G.switchcomspdt',
 'EEP_NF_THRESH': 'modalHeader2G.noiseFloorThreshCh', 'EEP_MISC_ENABLE': 'base_ext1.misc_enable',
 'EEP_OPFLAGS': 'baseEepHeader.opCapFlags.opFlags',
 'EEP_MODAL_2G': 'modalHeader2G', 'EEP_MODAL_5G': 'modalHeader5G',
 'EXT2_XATTEN_DB_LOW': 'base_ext2.xatten1DBLow', 'EXT2_XATTEN_MARGIN_LOW': 'base_ext2.xatten1MarginLow',
 'EXT2_XATTEN_DB_HIGH': 'base_ext2.xatten1DBHigh', 'EXT2_XATTEN_MARGIN_HIGH': 'base_ext2.xatten1MarginHigh',
 # transmit power: calibration piers and target powers
 'EEP_CAL_PIER_2G': 'calFreqPier2G', 'EEP_CAL_DATA_2G': 'calPierData2G',
 'EEP_CAL_PIER_5G': 'calFreqPier5G', 'EEP_CAL_DATA_5G': 'calPierData5G',
 'EEP_TGT_FBIN_CCK': 'calTarget_freqbin_Cck', 'EEP_TGT_CCK': 'calTargetPowerCck',
 'EEP_TGT_FBIN_2G': 'calTarget_freqbin_2G', 'EEP_TGT_2G': 'calTargetPower2G',
 'EEP_TGT_FBIN_5G': 'calTarget_freqbin_5G', 'EEP_TGT_5G': 'calTargetPower5G',
 'EXT1_TEMP_SLOPE_EXT': 'base_ext1.tempslopextension',
 'EXT2_TEMP_SLOPE_LOW': 'base_ext2.tempSlopeLow', 'EXT2_TEMP_SLOPE_HIGH': 'base_ext2.tempSlopeHigh',
}
# fields inside a modal header (the same layout for 2.4 and 5 GHz)
modal_fields = {
 'M_ANT_COMMON': 'antCtrlCommon', 'M_ANT_COMMON2': 'antCtrlCommon2', 'M_ANT_CHAIN': 'antCtrlChain',
 'M_XATTEN_DB': 'xatten1DB', 'M_XATTEN_MARGIN': 'xatten1Margin', 'M_NF_THRESH': 'noiseFloorThreshCh',
 'M_XPA_BIAS': 'xpaBiasLvl', 'M_TXEND_XPA_OFF': 'txEndToXpaOff', 'M_SWITCH_SPDT': 'switchcomspdt',
 'M_TEMP_SLOPE': 'tempSlope',
}
counts = {
 'NUM_CAL_PIERS_2G': 'AR9300_NUM_2G_CAL_PIERS', 'NUM_CAL_PIERS_5G': 'AR9300_NUM_5G_CAL_PIERS',
 'NUM_TGT_CCK': 'AR9300_NUM_2G_CCK_TARGET_POWERS', 'NUM_TGT_2G': 'AR9300_NUM_2G_20_TARGET_POWERS',
 'NUM_TGT_5G': 'AR9300_NUM_5G_20_TARGET_POWERS',
 'CAL_DATA_SIZE': 'sizeof(struct ar9300_cal_data_per_freq_op_loop)',
 'CAL_REF_POWER': 'offsetof(struct ar9300_cal_data_per_freq_op_loop, refPower)',
 'CAL_TEMP_MEAS': 'offsetof(struct ar9300_cal_data_per_freq_op_loop, tempMeas)',
 'TGT_LEGACY_SIZE': 'sizeof(struct cal_tgt_pow_legacy)',
}
code = STUBS + '\n'.join(defs) + '''
#define LE16(x) cpu_to_le16(x)
#define LE32(x) cpu_to_le32(x)
#define EXT_ADDITIVE (0x8000)
#define CTL_11A_EXT (CTL_11A | EXT_ADDITIVE)
#define CTL_11G_EXT (CTL_11G | EXT_ADDITIVE)
#define CTL_11B_EXT (CTL_11B | EXT_ADDITIVE)
#define CTL(_tpower, _flag) ((_tpower) | ((_flag) << 6))
struct ath_hw;
''' + ar_h + '\n' + ar_c[start:end] + '''
static const struct ar9300_eeprom *t[] = { &ar9300_default, &ar9300_x112, &ar9300_h116, &ar9300_h112, &ar9300_x113 };
int main(void) {
'''
for k, v in fields.items():
    code += f'printf("{k:24} equ %zu\\n", offsetof(struct ar9300_eeprom, {v}));\n'
for k, v in modal_fields.items():
    code += f'printf("{k:24} equ %zu\\n", offsetof(struct ar9300_modal_eep_header, {v}));\n'
for k, v in counts.items():
    code += f'printf("{k:24} equ %zu\\n", (size_t)({v}));\n'
code += '''printf("EEP_SIZE           equ %zu\\n", sizeof(struct ar9300_eeprom));
printf("\\neep_templates:                  ; template id, then the structure\\n");
for (int i = 0; i < 5; i++) {
    const unsigned char *b = (const unsigned char *)t[i];
    printf("    db %d\\n", t[i]->templateVersion);
    for (size_t j = 0; j < sizeof(struct ar9300_eeprom); j += 16) {
        printf("    db ");
        for (size_t k = j; k < j + 16 && k < sizeof(struct ar9300_eeprom); k++)
            printf("%s0x%02X", k == j ? "" : ",", b[k]);
        printf("\\n");
    }
}
printf("    db 0xFF\\n");
return 0; }
'''
tmpl = run_c(code, 'tmpl')
open(os.path.join(outdir, 'ar9300_templates.inc'), 'w').write(
    LICENSE + '; AR9300-family calibration templates and field offsets\n' + tmpl)
print('wrote ar9462_regs.inc and ar9300_templates.inc')
