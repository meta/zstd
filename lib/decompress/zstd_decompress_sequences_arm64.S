/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */

/*
 * Cross-platform ARM64 (AArch64 LP64 little-endian) fast sequence decompression
 * loop for libzstd. Supports both Linux ELF (with BTI/PAC notes) and macOS Mach-O.
 * Non-AArch64 / ILP32 / ZSTD_NO_ASM / MSan builds use the portable C path.
 */

#include "../common/portability_macros.h"

#if defined(__ELF__) && defined(__GNUC__)
.section .note.GNU-stack,"",%progbits

#if defined(__aarch64__)
.pushsection .note.gnu.property, "a"
.p2align 3
.long 4
.long 0x10
.long 0x5
.asciz "GNU"
.long 0xc0000000
.long 4
.long 3
.p2align 3
.popsection
#endif
#endif

#if defined(ZSTD_HAS_ARM64_SEQ_ASM) && !defined(ZSTD_DISABLE_ASM) && ZSTD_ASM_SUPPORTED && (defined(__ELF__) || defined(__APPLE__)) && defined(__aarch64__) && defined(__LP64__) && !defined(__ILP32__) && (defined(__LITTLE_ENDIAN__) || (defined(__BYTE_ORDER__) && (__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__)))

#ifdef __APPLE__
#  define CSYM(name) _##name
#  define LBL(name)  L##name
#  define RODATA_SECTION .section __TEXT,__const
#  define ADRP_SYM(reg, sym) adrp reg, sym@PAGE
#  define ADD_SYM(reg, sym)  add  reg, reg, sym@PAGEOFF
#else
#  define CSYM(name) name
#  define LBL(name)  .L##name
#  define RODATA_SECTION .section .rodata
#  define ADRP_SYM(reg, sym) adrp reg, sym
#  define ADD_SYM(reg, sym)  add  reg, reg, :lo12:sym
#endif

RODATA_SECTION
.p2align 4
LBL(overlap_masks):
    .byte 0,0,0,0, 0,0,0,0, 0,0,0,0, 0,0,0,0
    .byte 0,0,0,0, 0,0,0,0, 0,0,0,0, 0,0,0,0
    .byte 0,1,0,1, 0,1,0,1, 0,1,0,1, 0,1,0,1
    .byte 0,1,2,0, 1,2,0,1, 2,0,1,2, 0,1,2,0
    .byte 0,1,2,3, 0,1,2,3, 0,1,2,3, 0,1,2,3
    .byte 0,1,2,3, 4,0,1,2, 3,4,0,1, 2,3,4,0
    .byte 0,1,2,3, 4,5,0,1, 2,3,4,5, 0,1,2,3
    .byte 0,1,2,3, 4,5,6,0, 1,2,3,4, 5,6,0,1
    .byte 0,1,2,3, 4,5,6,7, 0,1,2,3, 4,5,6,7
    .byte 0,1,2,3, 4,5,6,7, 8,0,1,2, 3,4,5,6
    .byte 0,1,2,3, 4,5,6,7, 8,9,0,1, 2,3,4,5
    .byte 0,1,2,3, 4,5,6,7, 8,9,10,0, 1,2,3,4
    .byte 0,1,2,3, 4,5,6,7, 8,9,10,11, 0,1,2,3
    .byte 0,1,2,3, 4,5,6,7, 8,9,10,11, 12,0,1,2
    .byte 0,1,2,3, 4,5,6,7, 8,9,10,11, 12,13,0,1
    .byte 0,1,2,3, 4,5,6,7, 8,9,10,11, 12,13,14,0

LBL(overlap_steps):
    .byte 16, 16, 16, 15, 16, 15, 12, 14, 16, 9, 10, 11, 12, 13, 14, 15

.text
.globl CSYM(ZSTD_decompressSequences_fastLoop_arm64)
#ifdef __APPLE__
.private_extern CSYM(ZSTD_decompressSequences_fastLoop_arm64)
#else
.hidden CSYM(ZSTD_decompressSequences_fastLoop_arm64)
.type CSYM(ZSTD_decompressSequences_fastLoop_arm64), %function
#endif
.p2align 4
CSYM(ZSTD_decompressSequences_fastLoop_arm64):
    .cfi_startproc
    hint #34                        /* bti c */
    sub  sp, sp, #112
    .cfi_def_cfa_offset 112
    stp  x19, x20, [sp, #16]
    .cfi_rel_offset x19, 16
    .cfi_rel_offset x20, 24
    stp  x21, x22, [sp, #32]
    .cfi_rel_offset x21, 32
    .cfi_rel_offset x22, 40
    stp  x23, x24, [sp, #48]
    .cfi_rel_offset x23, 48
    .cfi_rel_offset x24, 56
    stp  x25, x26, [sp, #64]
    .cfi_rel_offset x25, 64
    .cfi_rel_offset x26, 72
    stp  x27, x28, [sp, #80]
    .cfi_rel_offset x27, 80
    .cfi_rel_offset x28, 88
    stp  x29, x30, [sp, #96]
    .cfi_rel_offset x29, 96
    .cfi_rel_offset x30, 104
    add  x29, sp, #96
    .cfi_def_cfa x29, 16
    str  x0,  [sp, #0]

    mov  x30, x0
    ldp  x0,  x1,  [x30, #0x00]     /* llTable, mlTable */
    ldp  x2,  x8,  [x30, #0x10]     /* ofTable, stateLL */
    ldp  x9,  x10, [x30, #0x20]     /* stateML, stateOffb */
    ldp  x11, x3,  [x30, #0x30]     /* bitPtr, bitLimit */
    ldp  x12, x13, [x30, #0x40]     /* bitsConsumed, bits */
    ldp  x14, x15, [x30, #0x50]     /* prevOff0, prevOff1 */
    ldp  x16, x17, [x30, #0x60]     /* prevOff2, op */
    ldp  x4,  x19, [x30, #0x70]     /* oend_w, litPtr */
    ldp  x5,  x6,  [x30, #0x80]     /* litEnd, prefixStart */
    ldr  x20,      [x30, #0x90]     /* nbSeq */

    cmp  x20, #1
    ccmp x11, x3, #0, hi
    b.lo LBL(exit)

.p2align 5
LBL(loop):
    /* 1. Parallel 64-bit loads of the 3 FSE entries (cyc 0..3) */
    ldr  x21, [x0, x8,  lsl #3]     /* llE */
    ldr  x22, [x1, x9,  lsl #3]     /* mlE */
    ldr  x23, [x2, x10, lsl #3]     /* ofE */

    /* 2. Fast SWAR sum tree (cyc 4..6):
     *    w7  = llE + mlE   -> [24..31] = llnbBits + mlnbBits
     *    w24 = w7  + ofE   -> [16..23] = totalBits, [24..31] = totalFseBits */
    add  w7,  w21, w22
    add  w24, w7,  w23
    ubfx w25, w24, #16, #8          /* totalBits */
    cmp  w25, #30
    b.hi LBL(exit)

    /* 3. Extract bit widths & decode matchLength (x27), litLength (x28) */
    ubfx w26, w23, #16, #8          /* ofBits */
    ubfx w27, w22, #16, #8          /* mlBits */
    ubfx w28, w21, #16, #8          /* llBits */

    lsl  x30, x13, x26              /* b1 = bits << ofBits */
    lsr  x30, x30, #1
    mvn  w27, w27
    lsr  x30, x30, x27
    add  x27, x30, x22, lsr #32     /* x27 = matchLength */

    sub  w30, w25, w28              /* ofBits + mlBits */
    lsl  x30, x13, x30              /* b2 = bits << (ofBits + mlBits) */
    lsr  x30, x30, #1
    mvn  w28, w28
    lsr  x30, x30, x28
    add  x28, x30, x21, lsr #32     /* x28 = litLength */

    /* 4. Fast path for normal offset (ofBits > 1): 3 instructions! */
    cmp  w26, #1
    b.ls LBL(repcode)

    neg  w30, w26                   /* 64 - ofBits (mod 64), ofBits >= 2 */
    lsr  x30, x13, x30
    add  x30, x30, x23, lsr #32     /* x30 = offset */

    /* Bounds checks BEFORE mutating architectural state */
    add  x26, x19, x28              /* iLitEnd */
    cmp  x26, x5
    b.hi LBL(exit)
    add  x26, x17, x28              /* oLitEnd */
    add  x26, x26, x27              /* oMatchEnd */
    cmp  x26, x4
    b.hi LBL(exit)
    add  x26, x17, x28              /* oLitEnd */
    sub  x26, x26, x6               /* dist = oLitEnd - prefixStart */
    cmp  x30, x26
    b.hi LBL(exit)

    /* Rotate prevOff (0-cycle rename!) */
    mov  x16, x15
    mov  x15, x14
    mov  x14, x30

LBL(commit_fse):
    /* 5. Short-chain SWAR bitstream reload + parallel FSE updates BEFORE copy! */
    add  w26, w12, w24, lsr #24     /* bitsConsumed + totalFseBits */
    add  w12, w26, w25              /* newBitsConsumed (zero-extended into x12) */
    sub  x11, x11, x12, lsr #3      /* bitPtr -= newBitsConsumed >> 3 */
    ldr  x24, [x11]                 /* nextRaw */
    AND  w12, w12, #7               /* new bitsConsumed */

    lsr  w8,  w21, #24              /* llnbBits */
    lsr  w9,  w22, #24              /* mlnbBits */
    lsr  w10, w23, #24              /* ofnbBits */

    add  w26, w25, w8               /* s_fse2 = totalBits + llnbBits */
    add  w7,  w25, w7,  lsr #24     /* s_fse3 = totalBits + (llnbBits + mlnbBits) */

    lsl  x25, x13, x25              /* b3 = bits << totalBits */
    lsl  x26, x13, x26              /* b4 = bits << s_fse2 */
    lsl  x7,  x13, x7               /* b5 = bits << s_fse3 */

    lsr  x25, x25, #1
    lsr  x26, x26, #1
    lsr  x7,  x7,  #1

    mvn  w8,  w8
    mvn  w9,  w9
    mvn  w10, w10

    lsr  x25, x25, x8
    lsr  x26, x26, x9
    lsr  x7,  x7,  x10

    add  x8,  x25, w21, uxth        /* NEW stateLL */
    add  x9,  x26, w22, uxth        /* NEW stateML */
    add  x10, x7,  w23, uxth        /* NEW stateOffb */

    lsl  x13, x24, x12              /* NEW bits = nextRaw << bitsConsumed */

    /* 6. Copy literals */
    ldr  q0,  [x19]
    str  q0,  [x17]
    add  x21, x17, x28              /* oLitEnd */
    add  x22, x19, x28              /* iLitEnd */
    cmp  x28, #16
    b.hi LBL(long_lit)
LBL(after_lit):
    mov  x19, x22                   /* litPtr = iLitEnd */

    /* 7. Copy match (unconditional 32B wildcopy for offset >= 16) */
    add  x17, x21, x27              /* new op = oMatchEnd */
    sub  x23, x21, x30              /* match = oLitEnd - offset */
    cmp  x30, #16
    b.lo LBL(short_off)
    ldr  q0,  [x23]
    str  q0,  [x21]
    ldr  q1,  [x23, #16]
    str  q1,  [x21, #16]
    cmp  x27, #32
    b.hi LBL(long_match)
LBL(after_match):
    sub  x20, x20, #1
    cmp  x20, #1
    ccmp x11, x3, #0, hi
    b.hs LBL(loop)
    b    LBL(exit)

.p2align 4
LBL(repcode):
    /* Branchless repcode decode for ofBits in {0, 1} */
    lsr  x30, x13, #1
    mvn  w26, w26
    lsr  x30, x30, x26              /* 0 if ofBits==0, top bit if ofBits==1 */
    add  x30, x30, x23, lsr #32     /* raw (0 if ofBits==0, 1..2 if ofBits==1) */
    cmp  xzr, x21, lsr #32          /* llBase == 0? */
    cinc x26, x30, eq               /* repCode in 0..3 */
    subs x30, x14, #1
    csinv x30, x30, xzr, ne         /* r3 */
    cmp  x26, #2
    csel x30, x16, x30, eq
    cmp  x26, #1
    csel x30, x15, x30, eq
    cmp  x26, #0
    csel x30, x14, x30, eq          /* x30 = offset */

    /* Bounds checks BEFORE mutating state */
    add  x7,  x19, x28
    cmp  x7,  x5
    b.hi LBL(exit)
    add  x7,  x17, x28              /* oLitEnd */
    add  x7,  x7,  x27              /* oMatchEnd */
    cmp  x7,  x4
    b.hi LBL(exit)
    add  x7,  x17, x28              /* oLitEnd */
    sub  x7,  x7,  x6               /* dist */
    subs x7,  x7,  x30
    b.lo LBL(exit)
    cbz  x30, LBL(exit)

    /* Commit prevOff0/1/2 */
    cmp  x26, #1
    csel x16, x15, x16, hi
    cmp  x26, #0
    csel x15, x14, x15, ne
    mov  x14, x30
    add  w7,  w21, w22              /* restore w7 = llE + mlE for commit_fse */
    b    LBL(commit_fse)

.p2align 4
LBL(long_lit):
    add  x23, x19, #16
    add  x24, x17, #16
1:  ldr  q0,  [x23], #16
    str  q0,  [x24], #16
    cmp  x24, x21
    b.lo 1b
    b    LBL(after_lit)

.p2align 4
LBL(long_match):
    add  x23, x23, #32
    add  x24, x21, #32
1:  ldr  q0,  [x23], #16
    str  q0,  [x24], #16
    cmp  x24, x17
    b.hs LBL(after_match)
    ldr  q1,  [x23], #16
    str  q1,  [x24], #16
    cmp  x24, x17
    b.lo 1b
    b    LBL(after_match)

.p2align 4
LBL(short_off):
    ADRP_SYM(x24, LBL(overlap_masks))
    ADD_SYM(x24, LBL(overlap_masks))
    add  x25, x24, x30, lsl #4
    ldr  q0,  [x23]
    ldr  q1,  [x25]
    tbl  v0.16b, {v0.16b}, v1.16b
    str  q0,  [x21]
    cmp  x27, #16
    b.ls LBL(after_match)
    ADRP_SYM(x24, LBL(overlap_steps))
    ADD_SYM(x24, LBL(overlap_steps))
    ldrb w25, [x24, x30]
    mov  x23, x21
    add  x24, x21, x25
1:  ldr  q0,  [x23]
    str  q0,  [x24]
    add  x23, x23, x25
    add  x24, x24, x25
    cmp  x24, x17
    b.lo 1b
    b    LBL(after_match)

.p2align 4
LBL(exit):
    ldr  x30, [sp, #0]
    str  x8,  [x30, #0x18]
    stp  x9,  x10, [x30, #0x20]
    str  x11, [x30, #0x30]
    stp  x12, x13, [x30, #0x40]
    stp  x14, x15, [x30, #0x50]
    stp  x16, x17, [x30, #0x60]
    str  x19, [x30, #0x78]
    str  x20, [x30, #0x90]

    .cfi_def_cfa sp, 112
    ldp  x29, x30, [sp, #96]
    .cfi_restore x30
    .cfi_restore x29
    ldp  x27, x28, [sp, #80]
    .cfi_restore x28
    .cfi_restore x27
    ldp  x25, x26, [sp, #64]
    .cfi_restore x26
    .cfi_restore x25
    ldp  x23, x24, [sp, #48]
    .cfi_restore x24
    .cfi_restore x23
    ldp  x21, x22, [sp, #32]
    .cfi_restore x22
    .cfi_restore x21
    ldp  x19, x20, [sp, #16]
    .cfi_restore x20
    .cfi_restore x19
    add  sp, sp, #112
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc
#ifndef __APPLE__
.size CSYM(ZSTD_decompressSequences_fastLoop_arm64), .-CSYM(ZSTD_decompressSequences_fastLoop_arm64)
#endif

#endif
