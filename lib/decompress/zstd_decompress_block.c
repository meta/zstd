/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */

/* zstd_decompress_block :
 * this module takes care of decompressing _compressed_ block */

/*-*******************************************************
*  Dependencies
*********************************************************/
#include "../common/zstd_deps.h"   /* ZSTD_memcpy, ZSTD_memmove, ZSTD_memset */
#include "../common/bmi2.h"
#include "../common/compiler.h"    /* prefetch */
#include "../common/mem.h"         /* low level memory routines */
#include <stddef.h>
#define FSE_STATIC_LINKING_ONLY
#include "../common/fse.h"
#include "../common/huf.h"
#include "../common/zstd_internal.h"
#include "zstd_decompress_internal.h"   /* ZSTD_DCtx */
#include "zstd_decompress_block.h"
#include "../common/bits.h"  /* ZSTD_highbit32 */

/*_*******************************************************
*  Macros
**********************************************************/

/* These two optional macros force the use one way or another of the two
 * ZSTD_decompressSequences implementations. You can't force in both directions
 * at the same time.
 */
#if defined(ZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT) && \
    defined(ZSTD_FORCE_DECOMPRESS_SEQUENCES_LONG)
#error "Cannot force the use of the short and the long ZSTD_decompressSequences variants!"
#endif


/*-*************************************************************
 *   Block decoding
 ***************************************************************/

static size_t ZSTD_blockSizeMax(ZSTD_DCtx const* dctx)
{
    size_t const blockSizeMax = dctx->isFrameDecompression ? dctx->fParams.blockSizeMax : ZSTD_BLOCKSIZE_MAX;
    assert(blockSizeMax <= ZSTD_BLOCKSIZE_MAX);
    return blockSizeMax;
}

/*! ZSTD_getcBlockSize() :
 *  Provides the size of compressed block from block header `src` */
size_t ZSTD_getcBlockSize(const void* src, size_t srcSize,
                          blockProperties_t* bpPtr)
{
    RETURN_ERROR_IF(srcSize < ZSTD_blockHeaderSize, srcSize_wrong, "");

    {   U32 const cBlockHeader = MEM_readLE24(src);
        U32 const cSize = cBlockHeader >> 3;
        bpPtr->lastBlock = cBlockHeader & 1;
        bpPtr->blockType = (blockType_e)((cBlockHeader >> 1) & 3);
        bpPtr->origSize = cSize;   /* only useful for RLE */
        if (bpPtr->blockType == bt_rle) return 1;
        RETURN_ERROR_IF(bpPtr->blockType == bt_reserved, corruption_detected, "");
        return cSize;
    }
}

/* Checks that litSize literals are allowed: dst is writable, and a block can hold them. */
static size_t ZSTD_checkLiteralsSize(const ZSTD_DCtx* dctx, const void* dst, size_t litSize)
{
    RETURN_ERROR_IF(litSize > 0 && dst == NULL, dstSize_tooSmall, "NULL not handled");
    RETURN_ERROR_IF(litSize > ZSTD_blockSizeMax(dctx), corruption_detected, "");
    return 0;
}

/* Small literals use litBuffer with zeroed wildcopy padding. Large literals use
 * [dst + dstCapacity - litSize, dst + dstCapacity), without padding.
 * For a block that fits, output never passes unread literals.
 * ZSTD_decompressSequences() protects them and moves the tail to litBuffer.
 * @pre litSize <= dstCapacity */
static BYTE* ZSTD_allocateLiteralsBuffer(ZSTD_DCtx* dctx, void* const dst, const size_t dstCapacity, const size_t litSize)
{
    assert(litSize <= dstCapacity);
    if (litSize <= ZSTD_LITBUFFER_SIZE) {
        dctx->litBufferLocation = ZSTD_not_in_dst;
        ZSTD_memset(dctx->litBuffer + litSize, 0, WILDCOPY_OVERLENGTH);
        return dctx->litBuffer;
    }
    dctx->litBufferLocation = ZSTD_in_dst;
    return (BYTE*)ZSTD_maybeNullPtrAdd(dst, (ptrdiff_t)(dstCapacity - litSize));
}

/* Decode literals into litBuffer or the end of dst; raw literals may reference src.
 * dstCapacity is the block's allowed output space.
 * @return bytes consumed from src, or an error */
static size_t ZSTD_decodeLiteralsBlock(ZSTD_DCtx* dctx,
                          const void* src, size_t srcSize,   /* note : srcSize < BLOCKSIZE */
                          void* dst, size_t dstCapacity)
{
    DEBUGLOG(5, "ZSTD_decodeLiteralsBlock");
    RETURN_ERROR_IF(srcSize < MIN_CBLOCK_SIZE, corruption_detected, "");

    {   const BYTE* const istart = (const BYTE*) src;
        SymbolEncodingType_e const litEncType = (SymbolEncodingType_e)(istart[0] & 3);
        switch(litEncType)
        {
        case set_repeat:
            DEBUGLOG(5, "set_repeat flag : re-using stats from previous compressed literals block");
            RETURN_ERROR_IF(dctx->litEntropy==0, dictionary_corrupted, "");
            ZSTD_FALLTHROUGH;

        case set_compressed:
            RETURN_ERROR_IF(srcSize < 5, corruption_detected, "srcSize >= MIN_CBLOCK_SIZE == 2; here we need up to 5 for case 3");
            {   size_t lhSize, litSize, litCSize;
                U32 singleStream=0;
                U32 const lhlCode = (istart[0] >> 2) & 3;
                U32 const lhc = MEM_readLE32(istart);
                size_t hufSuccess;
                BYTE* litBuffer;
                int const flags = 0
                    | (ZSTD_DCtx_get_bmi2(dctx) ? HUF_flags_bmi2 : 0)
                    | (ZSTD_DCtx_get_apxf(dctx) ? HUF_flags_apxf : 0)
                    | (dctx->disableHufAsm ? HUF_flags_disableAsm : 0);
                switch(lhlCode)
                {
                case 0: case 1: default:   /* note : default is impossible, since lhlCode into [0..3] */
                    /* 2 - 2 - 10 - 10 */
                    singleStream = !lhlCode;
                    lhSize = 3;
                    litSize  = (lhc >> 4) & 0x3FF;
                    litCSize = (lhc >> 14) & 0x3FF;
                    break;
                case 2:
                    /* 2 - 2 - 14 - 14 */
                    lhSize = 4;
                    litSize  = (lhc >> 4) & 0x3FFF;
                    litCSize = lhc >> 18;
                    break;
                case 3:
                    /* 2 - 2 - 18 - 18 */
                    lhSize = 5;
                    litSize  = (lhc >> 4) & 0x3FFFF;
                    litCSize = (lhc >> 22) + ((size_t)istart[4] << 10);
                    break;
                }
                FORWARD_IF_ERROR(ZSTD_checkLiteralsSize(dctx, dst, litSize), "");
                if (!singleStream)
                    RETURN_ERROR_IF(litSize < MIN_LITERALS_FOR_4_STREAMS, literals_headerWrong,
                        "Not enough literals (%zu) for the 4-streams mode (min %u)",
                        litSize, MIN_LITERALS_FOR_4_STREAMS);
                RETURN_ERROR_IF(litCSize + lhSize > srcSize, corruption_detected, "");
                RETURN_ERROR_IF(litSize > dstCapacity, dstSize_tooSmall, "");
                litBuffer = ZSTD_allocateLiteralsBuffer(dctx, dst, dstCapacity, litSize);

                /* prefetch huffman table if cold */
                if (dctx->ddictIsCold && (litSize > 768 /* heuristic */)) {
                    PREFETCH_AREA(dctx->HUFptr, sizeof(dctx->entropy.hufTable));
                }

                if (litEncType==set_repeat) {
                    if (singleStream) {
                        hufSuccess = HUF_decompress1X_usingDTable(
                            litBuffer, litSize, istart+lhSize, litCSize,
                            dctx->HUFptr, flags);
                    } else {
                        assert(litSize >= MIN_LITERALS_FOR_4_STREAMS);
                        hufSuccess = HUF_decompress4X_usingDTable(
                            litBuffer, litSize, istart+lhSize, litCSize,
                            dctx->HUFptr, flags);
                    }
                } else {
                    if (singleStream) {
                        /* Compressed literals must use the table-reading variant;
                         * the generic decoder also accepts raw/RLE data. */
#if defined(HUF_FORCE_DECOMPRESS_X2)
                        hufSuccess = HUF_decompress1X2_DCtx_wksp(
                            dctx->entropy.hufTable, litBuffer, litSize,
                            istart+lhSize, litCSize, dctx->workspace,
                            sizeof(dctx->workspace), flags);
#else
                        hufSuccess = HUF_decompress1X1_DCtx_wksp(
                            dctx->entropy.hufTable, litBuffer, litSize,
                            istart+lhSize, litCSize, dctx->workspace,
                            sizeof(dctx->workspace), flags);
#endif
                    } else {
                        hufSuccess = HUF_decompress4X_hufOnly_wksp(
                            dctx->entropy.hufTable, litBuffer, litSize,
                            istart+lhSize, litCSize, dctx->workspace,
                            sizeof(dctx->workspace), flags);
                    }
                }
                RETURN_ERROR_IF(HUF_isError(hufSuccess), corruption_detected, "");

                dctx->litPtr = litBuffer;
                dctx->litSize = litSize;
                dctx->litEntropy = 1;
                if (litEncType==set_compressed) dctx->HUFptr = dctx->entropy.hufTable;
                return litCSize + lhSize;
            }

        case set_basic:
            {   size_t litSize, lhSize;
                U32 const lhlCode = ((istart[0]) >> 2) & 3;
                switch(lhlCode)
                {
                case 0: case 2: default:   /* note : default is impossible, since lhlCode into [0..3] */
                    lhSize = 1;
                    litSize = istart[0] >> 3;
                    break;
                case 1:
                    lhSize = 2;
                    litSize = MEM_readLE16(istart) >> 4;
                    break;
                case 3:
                    lhSize = 3;
                    RETURN_ERROR_IF(srcSize<3, corruption_detected, "srcSize >= MIN_CBLOCK_SIZE == 2; here we need lhSize = 3");
                    litSize = MEM_readLE24(istart) >> 4;
                    break;
                }

                FORWARD_IF_ERROR(ZSTD_checkLiteralsSize(dctx, dst, litSize), "");
                RETURN_ERROR_IF(litSize > dstCapacity, dstSize_tooSmall, "");
                if (lhSize+litSize+WILDCOPY_OVERLENGTH > srcSize) {  /* risk reading beyond src buffer with wildcopy */
                    BYTE* const litBuffer = ZSTD_allocateLiteralsBuffer(dctx, dst, dstCapacity, litSize);
                    RETURN_ERROR_IF(litSize+lhSize > srcSize, corruption_detected, "");
                    ZSTD_memcpy(litBuffer, istart + lhSize, litSize);
                    dctx->litPtr = litBuffer;
                    dctx->litSize = litSize;
                    return lhSize+litSize;
                }
                /* direct reference into compressed stream */
                dctx->litPtr = istart+lhSize;
                dctx->litSize = litSize;
                dctx->litBufferLocation = ZSTD_not_in_dst;
                return lhSize+litSize;
            }

        case set_rle:
            {   U32 const lhlCode = ((istart[0]) >> 2) & 3;
                size_t litSize, lhSize;
                switch(lhlCode)
                {
                case 0: case 2: default:   /* note : default is impossible, since lhlCode into [0..3] */
                    lhSize = 1;
                    litSize = istart[0] >> 3;
                    break;
                case 1:
                    lhSize = 2;
                    RETURN_ERROR_IF(srcSize<3, corruption_detected, "srcSize >= MIN_CBLOCK_SIZE == 2; here we need lhSize+1 = 3");
                    litSize = MEM_readLE16(istart) >> 4;
                    break;
                case 3:
                    lhSize = 3;
                    RETURN_ERROR_IF(srcSize<4, corruption_detected, "srcSize >= MIN_CBLOCK_SIZE == 2; here we need lhSize+1 = 4");
                    litSize = MEM_readLE24(istart) >> 4;
                    break;
                }
                FORWARD_IF_ERROR(ZSTD_checkLiteralsSize(dctx, dst, litSize), "");
                RETURN_ERROR_IF(litSize > dstCapacity, dstSize_tooSmall, "");
                {   BYTE* const litBuffer = ZSTD_allocateLiteralsBuffer(dctx, dst, dstCapacity, litSize);
                    ZSTD_memset(litBuffer, istart[lhSize], litSize);
                    dctx->litPtr = litBuffer;
                }
                dctx->litSize = litSize;
                return lhSize+1;
            }
        default:
            RETURN_ERROR(corruption_detected, "impossible");
        }
    }
}

/* Hidden declaration for fullbench */
size_t ZSTD_decodeLiteralsBlock_wrapper(ZSTD_DCtx* dctx,
                          const void* src, size_t srcSize,
                          void* dst, size_t dstCapacity);
size_t ZSTD_decodeLiteralsBlock_wrapper(ZSTD_DCtx* dctx,
                          const void* src, size_t srcSize,
                          void* dst, size_t dstCapacity)
{
    dctx->isFrameDecompression = 0;
    return ZSTD_decodeLiteralsBlock(dctx, src, srcSize, dst, dstCapacity);
}

/* Default FSE distribution tables.
 * These are pre-calculated FSE decoding tables using default distributions as defined in specification :
 * https://github.com/facebook/zstd/blob/release/doc/zstd_compression_format.md#default-distributions
 * They were generated programmatically with following method :
 * - start from default distributions, present in /lib/common/zstd_internal.h
 * - generate tables normally, using ZSTD_buildFSETable()
 * - printout the content of tables
 * - prettify output, report below, test with fuzzer to ensure it's correct */

/* Default FSE distribution table for Literal Lengths */
static const ZSTD_seqSymbol LL_defaultDTable[(1<<LL_DEFAULTNORMLOG)+1] = {
     {  1,  1,  1, LL_DEFAULTNORMLOG},  /* header : fastMode, tableLog */
     /* nextState, nbAddBits, nbBits, baseVal */
     {  0,  0,  4,    0},  { 16,  0,  4,    0},
     { 32,  0,  5,    1},  {  0,  0,  5,    3},
     {  0,  0,  5,    4},  {  0,  0,  5,    6},
     {  0,  0,  5,    7},  {  0,  0,  5,    9},
     {  0,  0,  5,   10},  {  0,  0,  5,   12},
     {  0,  0,  6,   14},  {  0,  1,  5,   16},
     {  0,  1,  5,   20},  {  0,  1,  5,   22},
     {  0,  2,  5,   28},  {  0,  3,  5,   32},
     {  0,  4,  5,   48},  { 32,  6,  5,   64},
     {  0,  7,  5,  128},  {  0,  8,  6,  256},
     {  0, 10,  6, 1024},  {  0, 12,  6, 4096},
     { 32,  0,  4,    0},  {  0,  0,  4,    1},
     {  0,  0,  5,    2},  { 32,  0,  5,    4},
     {  0,  0,  5,    5},  { 32,  0,  5,    7},
     {  0,  0,  5,    8},  { 32,  0,  5,   10},
     {  0,  0,  5,   11},  {  0,  0,  6,   13},
     { 32,  1,  5,   16},  {  0,  1,  5,   18},
     { 32,  1,  5,   22},  {  0,  2,  5,   24},
     { 32,  3,  5,   32},  {  0,  3,  5,   40},
     {  0,  6,  4,   64},  { 16,  6,  4,   64},
     { 32,  7,  5,  128},  {  0,  9,  6,  512},
     {  0, 11,  6, 2048},  { 48,  0,  4,    0},
     { 16,  0,  4,    1},  { 32,  0,  5,    2},
     { 32,  0,  5,    3},  { 32,  0,  5,    5},
     { 32,  0,  5,    6},  { 32,  0,  5,    8},
     { 32,  0,  5,    9},  { 32,  0,  5,   11},
     { 32,  0,  5,   12},  {  0,  0,  6,   15},
     { 32,  1,  5,   18},  { 32,  1,  5,   20},
     { 32,  2,  5,   24},  { 32,  2,  5,   28},
     { 32,  3,  5,   40},  { 32,  4,  5,   48},
     {  0, 16,  6,65536},  {  0, 15,  6,32768},
     {  0, 14,  6,16384},  {  0, 13,  6, 8192},
};   /* LL_defaultDTable */

/* Default FSE distribution table for Offset Codes */
static const ZSTD_seqSymbol OF_defaultDTable[(1<<OF_DEFAULTNORMLOG)+1] = {
    {  1,  1,  1, OF_DEFAULTNORMLOG},  /* header : fastMode, tableLog */
    /* nextState, nbAddBits, nbBits, baseVal */
    {  0,  0,  5,    0},     {  0,  6,  4,   61},
    {  0,  9,  5,  509},     {  0, 15,  5,32765},
    {  0, 21,  5,2097149},   {  0,  3,  5,    5},
    {  0,  7,  4,  125},     {  0, 12,  5, 4093},
    {  0, 18,  5,262141},    {  0, 23,  5,8388605},
    {  0,  5,  5,   29},     {  0,  8,  4,  253},
    {  0, 14,  5,16381},     {  0, 20,  5,1048573},
    {  0,  2,  5,    1},     { 16,  7,  4,  125},
    {  0, 11,  5, 2045},     {  0, 17,  5,131069},
    {  0, 22,  5,4194301},   {  0,  4,  5,   13},
    { 16,  8,  4,  253},     {  0, 13,  5, 8189},
    {  0, 19,  5,524285},    {  0,  1,  5,    1},
    { 16,  6,  4,   61},     {  0, 10,  5, 1021},
    {  0, 16,  5,65533},     {  0, 28,  5,268435453},
    {  0, 27,  5,134217725}, {  0, 26,  5,67108861},
    {  0, 25,  5,33554429},  {  0, 24,  5,16777213},
};   /* OF_defaultDTable */


/* Default FSE distribution table for Match Lengths */
static const ZSTD_seqSymbol ML_defaultDTable[(1<<ML_DEFAULTNORMLOG)+1] = {
    {  1,  1,  1, ML_DEFAULTNORMLOG},  /* header : fastMode, tableLog */
    /* nextState, nbAddBits, nbBits, baseVal */
    {  0,  0,  6,    3},  {  0,  0,  4,    4},
    { 32,  0,  5,    5},  {  0,  0,  5,    6},
    {  0,  0,  5,    8},  {  0,  0,  5,    9},
    {  0,  0,  5,   11},  {  0,  0,  6,   13},
    {  0,  0,  6,   16},  {  0,  0,  6,   19},
    {  0,  0,  6,   22},  {  0,  0,  6,   25},
    {  0,  0,  6,   28},  {  0,  0,  6,   31},
    {  0,  0,  6,   34},  {  0,  1,  6,   37},
    {  0,  1,  6,   41},  {  0,  2,  6,   47},
    {  0,  3,  6,   59},  {  0,  4,  6,   83},
    {  0,  7,  6,  131},  {  0,  9,  6,  515},
    { 16,  0,  4,    4},  {  0,  0,  4,    5},
    { 32,  0,  5,    6},  {  0,  0,  5,    7},
    { 32,  0,  5,    9},  {  0,  0,  5,   10},
    {  0,  0,  6,   12},  {  0,  0,  6,   15},
    {  0,  0,  6,   18},  {  0,  0,  6,   21},
    {  0,  0,  6,   24},  {  0,  0,  6,   27},
    {  0,  0,  6,   30},  {  0,  0,  6,   33},
    {  0,  1,  6,   35},  {  0,  1,  6,   39},
    {  0,  2,  6,   43},  {  0,  3,  6,   51},
    {  0,  4,  6,   67},  {  0,  5,  6,   99},
    {  0,  8,  6,  259},  { 32,  0,  4,    4},
    { 48,  0,  4,    4},  { 16,  0,  4,    5},
    { 32,  0,  5,    7},  { 32,  0,  5,    8},
    { 32,  0,  5,   10},  { 32,  0,  5,   11},
    {  0,  0,  6,   14},  {  0,  0,  6,   17},
    {  0,  0,  6,   20},  {  0,  0,  6,   23},
    {  0,  0,  6,   26},  {  0,  0,  6,   29},
    {  0,  0,  6,   32},  {  0, 16,  6,65539},
    {  0, 15,  6,32771},  {  0, 14,  6,16387},
    {  0, 13,  6, 8195},  {  0, 12,  6, 4099},
    {  0, 11,  6, 2051},  {  0, 10,  6, 1027},
};   /* ML_defaultDTable */


static void ZSTD_buildSeqTable_rle(ZSTD_seqSymbol* dt, U32 baseValue, U8 nbAddBits)
{
    void* ptr = dt;
    ZSTD_seqSymbol_header* const DTableH = (ZSTD_seqSymbol_header*)ptr;
    ZSTD_seqSymbol* const cell = dt + 1;

    DTableH->tableLog = 0;
    DTableH->fastMode = 0;

    cell->nbBits = 0;
    cell->nextState = 0;
    assert(nbAddBits < 255);
    cell->nbAdditionalBits = nbAddBits;
    cell->baseValue = baseValue;
}


/* ZSTD_buildFSETable() :
 * generate FSE decoding table for one symbol (ll, ml or off)
 * cannot fail if input is valid =>
 * all inputs are presumed validated at this stage */
FORCE_INLINE_TEMPLATE
void ZSTD_buildFSETable_body(ZSTD_seqSymbol* dt,
            const short* normalizedCounter, unsigned maxSymbolValue,
            const U32* baseValue, const U8* nbAdditionalBits,
            unsigned tableLog, void* wksp, size_t wkspSize)
{
    ZSTD_seqSymbol* const tableDecode = dt+1;
    U32 const maxSV1 = maxSymbolValue + 1;
    U32 const tableSize = 1 << tableLog;

    U16* symbolNext = (U16*)wksp;
    BYTE* spread = (BYTE*)(symbolNext + MaxSeq + 1);
    U32 highThreshold = tableSize - 1;


    /* Sanity Checks */
    assert(maxSymbolValue <= MaxSeq);
    assert(tableLog <= MaxFSELog);
    assert(wkspSize >= ZSTD_BUILD_FSE_TABLE_WKSP_SIZE);
    (void)wkspSize;
    /* Init, lay down lowprob symbols */
    {   ZSTD_seqSymbol_header DTableH;
        DTableH.tableLog = tableLog;
        DTableH.fastMode = 1;
        {   S16 const largeLimit= (S16)(1 << (tableLog-1));
            U32 s;
            for (s=0; s<maxSV1; s++) {
                if (normalizedCounter[s]==-1) {
                    tableDecode[highThreshold--].baseValue = s;
                    symbolNext[s] = 1;
                } else {
                    if (normalizedCounter[s] >= largeLimit) DTableH.fastMode=0;
                    assert(normalizedCounter[s]>=0);
                    symbolNext[s] = (U16)normalizedCounter[s];
        }   }   }
        ZSTD_memcpy(dt, &DTableH, sizeof(DTableH));
    }

    /* Spread symbols */
    assert(tableSize <= 512);
    /* Specialized symbol spreading for the case when there are
     * no low probability (-1 count) symbols. When compressing
     * small blocks we avoid low probability symbols to hit this
     * case, since header decoding speed matters more.
     */
    if (highThreshold == tableSize - 1) {
        size_t const tableMask = tableSize-1;
        size_t const step = FSE_TABLESTEP(tableSize);
        /* First lay down the symbols in order.
         * We use a uint64_t to lay down 8 bytes at a time. This reduces branch
         * misses since small blocks generally have small table logs, so nearly
         * all symbols have counts <= 8. We ensure we have 8 bytes at the end of
         * our buffer to handle the over-write.
         */
        {
            U64 const add = 0x0101010101010101ull;
            size_t pos = 0;
            U64 sv = 0;
            U32 s;
            for (s=0; s<maxSV1; ++s, sv += add) {
                int i;
                int const n = normalizedCounter[s];
                MEM_write64(spread + pos, sv);
                for (i = 8; i < n; i += 8) {
                    MEM_write64(spread + pos + i, sv);
                }
                assert(n>=0);
                pos += (size_t)n;
            }
        }
        /* Now we spread those positions across the table.
         * The benefit of doing it in two stages is that we avoid the
         * variable size inner loop, which caused lots of branch misses.
         * Now we can run through all the positions without any branch misses.
         * We unroll the loop twice, since that is what empirically worked best.
         */
        {
            size_t position = 0;
            size_t s;
            size_t const unroll = 2;
            assert(tableSize % unroll == 0); /* FSE_MIN_TABLELOG is 5 */
            for (s = 0; s < (size_t)tableSize; s += unroll) {
                size_t u;
                for (u = 0; u < unroll; ++u) {
                    size_t const uPosition = (position + (u * step)) & tableMask;
                    tableDecode[uPosition].baseValue = spread[s + u];
                }
                position = (position + (unroll * step)) & tableMask;
            }
            assert(position == 0);
        }
    } else {
        U32 const tableMask = tableSize-1;
        U32 const step = FSE_TABLESTEP(tableSize);
        U32 s, position = 0;
        for (s=0; s<maxSV1; s++) {
            int i;
            int const n = normalizedCounter[s];
            for (i=0; i<n; i++) {
                tableDecode[position].baseValue = s;
                position = (position + step) & tableMask;
                while (UNLIKELY(position > highThreshold)) position = (position + step) & tableMask;   /* lowprob area */
        }   }
        assert(position == 0); /* position must reach all cells once, otherwise normalizedCounter is incorrect */
    }

    /* Build Decoding table */
    {
        U32 u;
        for (u=0; u<tableSize; u++) {
            U32 const symbol = tableDecode[u].baseValue;
            U32 const nextState = symbolNext[symbol]++;
            tableDecode[u].nbBits = (BYTE) (tableLog - ZSTD_highbit32(nextState) );
            tableDecode[u].nextState = (U16) ( (nextState << tableDecode[u].nbBits) - tableSize);
            assert(nbAdditionalBits[symbol] < 255);
            tableDecode[u].nbAdditionalBits = nbAdditionalBits[symbol];
            tableDecode[u].baseValue = baseValue[symbol];
        }
    }
}

/* Avoids the FORCE_INLINE of the _body() function. */
static void ZSTD_buildFSETable_body_default(ZSTD_seqSymbol* dt,
            const short* normalizedCounter, unsigned maxSymbolValue,
            const U32* baseValue, const U8* nbAdditionalBits,
            unsigned tableLog, void* wksp, size_t wkspSize)
{
    ZSTD_buildFSETable_body(dt, normalizedCounter, maxSymbolValue,
            baseValue, nbAdditionalBits, tableLog, wksp, wkspSize);
}

#if DYNAMIC_BMI2
BMI2_TARGET_ATTRIBUTE static void ZSTD_buildFSETable_body_bmi2(ZSTD_seqSymbol* dt,
            const short* normalizedCounter, unsigned maxSymbolValue,
            const U32* baseValue, const U8* nbAdditionalBits,
            unsigned tableLog, void* wksp, size_t wkspSize)
{
    ZSTD_buildFSETable_body(dt, normalizedCounter, maxSymbolValue,
            baseValue, nbAdditionalBits, tableLog, wksp, wkspSize);
}
#else
#define ZSTD_buildFSETable_body_bmi2 ZSTD_buildFSETable_body_default
#endif

void ZSTD_buildFSETable(ZSTD_seqSymbol* dt,
            const short* normalizedCounter, unsigned maxSymbolValue,
            const U32* baseValue, const U8* nbAdditionalBits,
            unsigned tableLog, void* wksp, size_t wkspSize, int bmi2)
{
    if (ZSTD_USE_BMI2(bmi2)) {
        ZSTD_buildFSETable_body_bmi2(dt, normalizedCounter, maxSymbolValue,
                baseValue, nbAdditionalBits, tableLog, wksp, wkspSize);
        return;
    }
    (void)bmi2;
    ZSTD_buildFSETable_body_default(dt, normalizedCounter, maxSymbolValue,
            baseValue, nbAdditionalBits, tableLog, wksp, wkspSize);
}


/*! ZSTD_buildSeqTable() :
 * @return : nb bytes read from src,
 *           or an error code if it fails */
static size_t ZSTD_buildSeqTable(ZSTD_seqSymbol* DTableSpace, const ZSTD_seqSymbol** DTablePtr,
                                 SymbolEncodingType_e type, unsigned max, U32 maxLog,
                                 const void* src, size_t srcSize,
                                 const U32* baseValue, const U8* nbAdditionalBits,
                                 const ZSTD_seqSymbol* defaultTable, U32 flagRepeatTable,
                                 int ddictIsCold, int nbSeq, U32* wksp, size_t wkspSize,
                                 int bmi2)
{
    switch(type)
    {
    case set_rle :
        RETURN_ERROR_IF(!srcSize, srcSize_wrong, "");
        RETURN_ERROR_IF((*(const BYTE*)src) > max, corruption_detected, "");
        {   U32 const symbol = *(const BYTE*)src;
            U32 const baseline = baseValue[symbol];
            U8 const nbBits = nbAdditionalBits[symbol];
            ZSTD_buildSeqTable_rle(DTableSpace, baseline, nbBits);
        }
        *DTablePtr = DTableSpace;
        return 1;
    case set_basic :
        *DTablePtr = defaultTable;
        return 0;
    case set_repeat:
        RETURN_ERROR_IF(!flagRepeatTable, corruption_detected, "");
        /* prefetch FSE table if used */
        if (ddictIsCold && (nbSeq > 24 /* heuristic */)) {
            const void* const pStart = *DTablePtr;
            size_t const pSize = sizeof(ZSTD_seqSymbol) * (SEQSYMBOL_TABLE_SIZE(maxLog));
            PREFETCH_AREA(pStart, pSize);
        }
        return 0;
    case set_compressed :
        {   unsigned tableLog;
            S16 norm[MaxSeq+1];
            size_t const headerSize = FSE_readNCount(norm, &max, &tableLog, src, srcSize);
            RETURN_ERROR_IF(FSE_isError(headerSize), corruption_detected, "");
            RETURN_ERROR_IF(tableLog > maxLog, corruption_detected, "");
            ZSTD_buildFSETable(DTableSpace, norm, max, baseValue, nbAdditionalBits, tableLog, wksp, wkspSize, bmi2);
            *DTablePtr = DTableSpace;
            return headerSize;
        }
    default :
        assert(0);
        RETURN_ERROR(GENERIC, "impossible");
    }
}

size_t ZSTD_decodeSeqHeaders(ZSTD_DCtx* dctx, int* nbSeqPtr,
                             const void* src, size_t srcSize)
{
    const BYTE* const istart = (const BYTE*)src;
    const BYTE* const iend = istart + srcSize;
    const BYTE* ip = istart;
    int nbSeq;
    DEBUGLOG(5, "ZSTD_decodeSeqHeaders");

    /* check */
    RETURN_ERROR_IF(srcSize < MIN_SEQUENCES_SIZE, srcSize_wrong, "");

    /* SeqHead */
    nbSeq = *ip++;
    if (nbSeq > 0x7F) {
        if (nbSeq == 0xFF) {
            RETURN_ERROR_IF(ip+2 > iend, srcSize_wrong, "");
            nbSeq = MEM_readLE16(ip) + LONGNBSEQ;
            ip+=2;
        } else {
            RETURN_ERROR_IF(ip >= iend, srcSize_wrong, "");
            nbSeq = ((nbSeq-0x80)<<8) + *ip++;
        }
    }
    *nbSeqPtr = nbSeq;

    if (nbSeq == 0) {
        /* No sequence : section ends immediately */
        RETURN_ERROR_IF(ip != iend, corruption_detected,
            "extraneous data present in the Sequences section");
        return (size_t)(ip - istart);
    }

    /* FSE table descriptors */
    RETURN_ERROR_IF(ip+1 > iend, srcSize_wrong, ""); /* minimum possible size: 1 byte for symbol encoding types */
    RETURN_ERROR_IF(*ip & 3, corruption_detected, ""); /* The last field, Reserved, must be all-zeroes. */
    {   SymbolEncodingType_e const LLtype = (SymbolEncodingType_e)(*ip >> 6);
        SymbolEncodingType_e const OFtype = (SymbolEncodingType_e)((*ip >> 4) & 3);
        SymbolEncodingType_e const MLtype = (SymbolEncodingType_e)((*ip >> 2) & 3);
        ip++;

        /* Build DTables */
        assert(ip <= iend);
        {   size_t const llhSize = ZSTD_buildSeqTable(dctx->entropy.LLTable, &dctx->LLTptr,
                                                      LLtype, MaxLL, LLFSELog,
                                                      ip, (size_t)(iend-ip),
                                                      LL_base, LL_bits,
                                                      LL_defaultDTable, dctx->fseEntropy,
                                                      dctx->ddictIsCold, nbSeq,
                                                      dctx->workspace, sizeof(dctx->workspace),
                                                      ZSTD_DCtx_get_bmi2(dctx));
            RETURN_ERROR_IF(ZSTD_isError(llhSize), corruption_detected, "ZSTD_buildSeqTable failed");
            ip += llhSize;
        }

        assert(ip <= iend);
        {   size_t const ofhSize = ZSTD_buildSeqTable(dctx->entropy.OFTable, &dctx->OFTptr,
                                                      OFtype, MaxOff, OffFSELog,
                                                      ip, (size_t)(iend-ip),
                                                      OF_base, OF_bits,
                                                      OF_defaultDTable, dctx->fseEntropy,
                                                      dctx->ddictIsCold, nbSeq,
                                                      dctx->workspace, sizeof(dctx->workspace),
                                                      ZSTD_DCtx_get_bmi2(dctx));
            RETURN_ERROR_IF(ZSTD_isError(ofhSize), corruption_detected, "ZSTD_buildSeqTable failed");
            ip += ofhSize;
        }

        assert(ip <= iend);
        {   size_t const mlhSize = ZSTD_buildSeqTable(dctx->entropy.MLTable, &dctx->MLTptr,
                                                      MLtype, MaxML, MLFSELog,
                                                      ip, (size_t)(iend-ip),
                                                      ML_base, ML_bits,
                                                      ML_defaultDTable, dctx->fseEntropy,
                                                      dctx->ddictIsCold, nbSeq,
                                                      dctx->workspace, sizeof(dctx->workspace),
                                                      ZSTD_DCtx_get_bmi2(dctx));
            RETURN_ERROR_IF(ZSTD_isError(mlhSize), corruption_detected, "ZSTD_buildSeqTable failed");
            ip += mlhSize;
        }
    }

    return (size_t)(ip-istart);
}


typedef struct {
    size_t litLength;
    size_t matchLength;
    size_t offset;
} seq_t;

typedef struct {
    const ZSTD_seqSymbol* statePtr;
    const ZSTD_seqSymbol* table;
} ZSTD_fseState;

typedef struct {
    BIT_DStream_t DStream;
    ZSTD_fseState stateLL;
    ZSTD_fseState stateOffb;
    ZSTD_fseState stateML;
    size_t prevOffset[ZSTD_REP_NUM];
} seqState_t;

static void ZSTD_copy4(void* dst, const void* src) { ZSTD_memcpy(dst, src, 4); }

/*! ZSTD_overlapCopy8() :
 *  Copies 8 bytes from ip to op and updates op and ip where ip <= op.
 *  If the offset is < 8 then the offset is spread to at least 8 bytes.
 *
 *  Precondition: *ip <= *op
 *  Postcondition: *op - *ip >= 8
 */
HINT_INLINE void ZSTD_overlapCopy8(BYTE** op, BYTE const** ip, size_t offset)
{
    assert(*ip <= *op);
    if (offset < 8) {
        /* close range match, overlap */
        static const U32 dec32table[] = { 0, 1, 2, 1, 4, 4, 4, 4 };   /* added */
        static const int dec64table[] = { 8, 8, 8, 7, 8, 9,10,11 };   /* subtracted */
        int const sub2 = dec64table[offset];
        BYTE const* const ip1 = *ip + dec32table[offset];   /* ip1 <= *op */
        (*op)[0] = (*ip)[0];
        (*op)[1] = (*ip)[1];
        (*op)[2] = (*ip)[2];
        (*op)[3] = (*ip)[3];
        ZSTD_copy4(*op+4, ip1);
        /* Add 8 before subtracting sub2, so no pointer before *ip is formed. */
        *ip = ip1 + (8 - sub2);
    } else {
        ZSTD_copy8(*op, *ip);
        *ip += 8;
    }
    *op += 8;
    assert(*op - *ip >= 8);
}

FORCE_INLINE_TEMPLATE void
ZSTD_initFseState(ZSTD_fseState* DStatePtr, BIT_DStream_t* bitD, const ZSTD_seqSymbol* dt)
{
    const void* ptr = dt;
    const ZSTD_seqSymbol_header* const DTableH = (const ZSTD_seqSymbol_header*)ptr;
    size_t const state = BIT_readBits(bitD, DTableH->tableLog);
    DEBUGLOG(6, "ZSTD_initFseState : val=%u using %u bits",
                (U32)state, DTableH->tableLog);
    BIT_reloadDStream(bitD);
    DStatePtr->table = dt + 1;
    DStatePtr->statePtr = DStatePtr->table + state;
}

FORCE_INLINE_TEMPLATE void
ZSTD_updateFseStateWithDInfo(ZSTD_fseState* DStatePtr, BIT_DStream_t* bitD, U16 nextState, U32 nbBits)
{
    size_t const lowBits = BIT_readBits(bitD, nbBits);
    DStatePtr->statePtr = DStatePtr->table + nextState + lowBits;
}

/* We need to add at most (ZSTD_WINDOWLOG_MAX_32 - 1) bits to read the maximum
 * offset bits. But we can only read at most STREAM_ACCUMULATOR_MIN_32
 * bits before reloading. This value is the maximum number of bytes we read
 * after reloading when we are decoding long offsets.
 */
#define LONG_OFFSETS_MAX_EXTRA_BITS_32                       \
    (ZSTD_WINDOWLOG_MAX_32 > STREAM_ACCUMULATOR_MIN_32       \
        ? ZSTD_WINDOWLOG_MAX_32 - STREAM_ACCUMULATOR_MIN_32  \
        : 0)

typedef enum { ZSTD_lo_isRegularOffset, ZSTD_lo_isLongOffset=1 } ZSTD_longOffset_e;

/**
 * ZSTD_decodeSequence():
 * @p longOffsets : tells the decoder to reload more bit while decoding large offsets
 *                  only used in 32-bit mode
 * @return : Sequence (litL + matchL + offset)
 */
FORCE_INLINE_TEMPLATE seq_t
ZSTD_decodeSequence(seqState_t* seqState, const ZSTD_longOffset_e longOffsets, const int isLastSeq)
{
    seq_t seq;
/* This variant only reloads the bitstream for a 64-bit size_t, so exclude the ILP32 ABIs (x32, aarch64 ILP32). */
#if (defined(__aarch64__) || (defined(__clang__) && defined(__x86_64__))) && !defined(__ILP32__)
    size_t prevOffset0 = seqState->prevOffset[0];
    size_t prevOffset1 = seqState->prevOffset[1];
    size_t prevOffset2 = seqState->prevOffset[2];
    /*
     * ZSTD_seqSymbol is a 64 bits wide structure.
     * It can be loaded in one operation
     * and its fields extracted by simply shifting or bit-extracting on aarch64.
     * GCC doesn't recognize this and generates more unnecessary ldr/ldrb/ldrh
     * operations that cause performance drop. This can be avoided by using this
     * ZSTD_memcpy hack.
     */
#  if defined(__GNUC__) && !defined(__clang__)
    ZSTD_seqSymbol llDInfoS, mlDInfoS, ofDInfoS;
    ZSTD_seqSymbol* const llDInfo = &llDInfoS;
    ZSTD_seqSymbol* const mlDInfo = &mlDInfoS;
    ZSTD_seqSymbol* const ofDInfo = &ofDInfoS;
    ZSTD_memcpy(llDInfo, seqState->stateLL.statePtr, sizeof(ZSTD_seqSymbol));
    ZSTD_memcpy(mlDInfo, seqState->stateML.statePtr, sizeof(ZSTD_seqSymbol));
    ZSTD_memcpy(ofDInfo, seqState->stateOffb.statePtr, sizeof(ZSTD_seqSymbol));
#  else
    const ZSTD_seqSymbol* const llDInfo = seqState->stateLL.statePtr;
    const ZSTD_seqSymbol* const mlDInfo = seqState->stateML.statePtr;
    const ZSTD_seqSymbol* const ofDInfo = seqState->stateOffb.statePtr;
#  endif
    (void)longOffsets;
    seq.matchLength = mlDInfo->baseValue;
    seq.litLength = llDInfo->baseValue;
    {   U32 const ofBase = ofDInfo->baseValue;
        BYTE const llBits = llDInfo->nbAdditionalBits;
        BYTE const mlBits = mlDInfo->nbAdditionalBits;
        BYTE const ofBits = ofDInfo->nbAdditionalBits;
        BYTE const totalBits = llBits+mlBits+ofBits;

        U16 const llNext = llDInfo->nextState;
        U16 const mlNext = mlDInfo->nextState;
        U16 const ofNext = ofDInfo->nextState;
        U32 const llnbBits = llDInfo->nbBits;
        U32 const mlnbBits = mlDInfo->nbBits;
        U32 const ofnbBits = ofDInfo->nbBits;

        assert(llBits <= MaxLLBits);
        assert(mlBits <= MaxMLBits);
        assert(ofBits <= MaxOff);
        /* sequence */
        {   size_t offset;
            if (ofBits > 1) {
                ZSTD_STATIC_ASSERT(ZSTD_lo_isLongOffset == 1);
                ZSTD_STATIC_ASSERT(LONG_OFFSETS_MAX_EXTRA_BITS_32 == 5);
                ZSTD_STATIC_ASSERT(STREAM_ACCUMULATOR_MIN_32 > LONG_OFFSETS_MAX_EXTRA_BITS_32);
                ZSTD_STATIC_ASSERT(STREAM_ACCUMULATOR_MIN_32 - LONG_OFFSETS_MAX_EXTRA_BITS_32 >= MaxMLBits);
                offset = ofBase + BIT_readBitsFast(&seqState->DStream, ofBits/*>0*/);   /* <=  (ZSTD_WINDOWLOG_MAX-1) bits */
                prevOffset2 = prevOffset1;
                prevOffset1 = prevOffset0;
                prevOffset0 = offset;
            } else {
                U32 const ll0 = (llDInfo->baseValue == 0);
                if (LIKELY((ofBits == 0))) {
                    if (ll0) {
                        offset = prevOffset1;
                        prevOffset1 = prevOffset0;
                        prevOffset0 = offset;
                    } else {
                        offset = prevOffset0;
                    }
                } else {
                    offset = ofBase + ll0 + BIT_readBitsFast(&seqState->DStream, 1);
                    {   size_t temp = (offset == 1)   ? prevOffset1
                                      : (offset == 3) ? prevOffset0 - 1
                                      : (offset >= 2) ? prevOffset2
                                      : prevOffset0;
                        /* 0 is not valid: input corrupted => force offset to -1 =>
                         * corruption detected when the sequence is executed.
                         */
                        temp -= !temp;
                        prevOffset2 = (offset == 1) ? prevOffset2 : prevOffset1;
                        prevOffset1 = prevOffset0;
                        prevOffset0 = offset = temp;
            }   }   }
            seq.offset = offset;
        }

        if (mlBits > 0)
            seq.matchLength += BIT_readBitsFast(&seqState->DStream, mlBits/*>0*/);

        if (UNLIKELY(totalBits >= STREAM_ACCUMULATOR_MIN_64-(LLFSELog+MLFSELog+OffFSELog)))
            BIT_reloadDStream(&seqState->DStream);

        /* Ensure there are enough bits to read the rest of data in 64-bit mode. */
        ZSTD_STATIC_ASSERT(16+LLFSELog+MLFSELog+OffFSELog < STREAM_ACCUMULATOR_MIN_64);

        if (llBits > 0)
            seq.litLength += BIT_readBitsFast(&seqState->DStream, llBits/*>0*/);

        DEBUGLOG(6, "seq: litL=%u, matchL=%u, offset=%u",
                    (U32)seq.litLength, (U32)seq.matchLength, (U32)seq.offset);

        if (!isLastSeq) {
            /* Don't update FSE state for last sequence. */
            ZSTD_updateFseStateWithDInfo(&seqState->stateLL, &seqState->DStream, llNext, llnbBits);    /* <=  9 bits */
            ZSTD_updateFseStateWithDInfo(&seqState->stateML, &seqState->DStream, mlNext, mlnbBits);    /* <=  9 bits */
            ZSTD_updateFseStateWithDInfo(&seqState->stateOffb, &seqState->DStream, ofNext, ofnbBits);  /* <=  8 bits */
            BIT_reloadDStream(&seqState->DStream);
        }
    }
    seqState->prevOffset[0] = prevOffset0;
    seqState->prevOffset[1] = prevOffset1;
    seqState->prevOffset[2] = prevOffset2;
#else   /* !defined(__aarch64__) */
    size_t prevOffset0 = seqState->prevOffset[0];
    size_t prevOffset1 = seqState->prevOffset[1];
    size_t prevOffset2 = seqState->prevOffset[2];
    const ZSTD_seqSymbol* const llDInfo = seqState->stateLL.statePtr;
    const ZSTD_seqSymbol* const mlDInfo = seqState->stateML.statePtr;
    const ZSTD_seqSymbol* const ofDInfo = seqState->stateOffb.statePtr;
    seq.matchLength = mlDInfo->baseValue;
    seq.litLength = llDInfo->baseValue;
    {   U32 const ofBase = ofDInfo->baseValue;
        BYTE const llBits = llDInfo->nbAdditionalBits;
        BYTE const mlBits = mlDInfo->nbAdditionalBits;
        BYTE const ofBits = ofDInfo->nbAdditionalBits;
        BYTE const totalBits = llBits+mlBits+ofBits;

        assert(llBits <= MaxLLBits);
        assert(mlBits <= MaxMLBits);
        assert(ofBits <= MaxOff);
        /* sequence */
        {   size_t offset;
            if (ofBits > 1) {
                ZSTD_STATIC_ASSERT(ZSTD_lo_isLongOffset == 1);
                ZSTD_STATIC_ASSERT(LONG_OFFSETS_MAX_EXTRA_BITS_32 == 5);
                ZSTD_STATIC_ASSERT(STREAM_ACCUMULATOR_MIN_32 > LONG_OFFSETS_MAX_EXTRA_BITS_32);
                ZSTD_STATIC_ASSERT(STREAM_ACCUMULATOR_MIN_32 - LONG_OFFSETS_MAX_EXTRA_BITS_32 >= MaxMLBits);
                if (MEM_32bits() && longOffsets && (ofBits >= STREAM_ACCUMULATOR_MIN_32)) {
                    /* Always read extra bits, this keeps the logic simple,
                     * avoids branches, and avoids accidentally reading 0 bits.
                     */
                    U32 const extraBits = LONG_OFFSETS_MAX_EXTRA_BITS_32;
                    offset = ofBase + (BIT_readBitsFast(&seqState->DStream, ofBits - extraBits) << extraBits);
                    BIT_reloadDStream(&seqState->DStream);
                    offset += BIT_readBitsFast(&seqState->DStream, extraBits);
                } else {
                    offset = ofBase + BIT_readBitsFast(&seqState->DStream, ofBits/*>0*/);   /* <=  (ZSTD_WINDOWLOG_MAX-1) bits */
                    if (MEM_32bits()) BIT_reloadDStream(&seqState->DStream);
                }
                prevOffset2 = prevOffset1;
                prevOffset1 = prevOffset0;
                prevOffset0 = offset;
            } else {
                U32 const ll0 = (llDInfo->baseValue == 0);
                if (LIKELY((ofBits == 0))) {
                    if (ll0) {
                        offset = prevOffset1;
                        prevOffset1 = prevOffset0;
                        prevOffset0 = offset;
                    } else {
                        offset = prevOffset0;
                    }
                } else {
                    offset = ofBase + ll0 + BIT_readBitsFast(&seqState->DStream, 1);
                    {   size_t temp = (offset == 1)   ? prevOffset1
                                      : (offset == 3) ? prevOffset0 - 1
                                      : (offset >= 2) ? prevOffset2
                                      : prevOffset0;
                        temp -= !temp; /* 0 is not valid: input corrupted => force offset to -1 => corruption detected when the sequence is executed */
                        prevOffset2 = (offset == 1) ? prevOffset2 : prevOffset1;
                        prevOffset1 = prevOffset0;
                        prevOffset0 = offset = temp;
            }   }   }
            seq.offset = offset;
        }

        if (mlBits > 0)
            seq.matchLength += BIT_readBitsFast(&seqState->DStream, mlBits/*>0*/);

        if (MEM_32bits() && (mlBits+llBits >= STREAM_ACCUMULATOR_MIN_32-LONG_OFFSETS_MAX_EXTRA_BITS_32))
            BIT_reloadDStream(&seqState->DStream);
        if (MEM_64bits() && UNLIKELY(totalBits >= STREAM_ACCUMULATOR_MIN_64-(LLFSELog+MLFSELog+OffFSELog)))
            BIT_reloadDStream(&seqState->DStream);
        /* Ensure there are enough bits to read the rest of data in 64-bit mode. */
        ZSTD_STATIC_ASSERT(16+LLFSELog+MLFSELog+OffFSELog < STREAM_ACCUMULATOR_MIN_64);

        if (llBits > 0)
            seq.litLength += BIT_readBitsFast(&seqState->DStream, llBits/*>0*/);

        if (MEM_32bits())
            BIT_reloadDStream(&seqState->DStream);

        DEBUGLOG(6, "seq: litL=%u, matchL=%u, offset=%u",
                    (U32)seq.litLength, (U32)seq.matchLength, (U32)seq.offset);

        if (!isLastSeq) {
            /* Don't update FSE state for last sequence. */
            ZSTD_updateFseStateWithDInfo(&seqState->stateLL, &seqState->DStream,
                                         llDInfo->nextState, llDInfo->nbBits);    /* <=  9 bits */
            ZSTD_updateFseStateWithDInfo(&seqState->stateML, &seqState->DStream,
                                         mlDInfo->nextState, mlDInfo->nbBits);    /* <=  9 bits */
            if (MEM_32bits()) BIT_reloadDStream(&seqState->DStream);    /* <= 18 bits */
            ZSTD_updateFseStateWithDInfo(&seqState->stateOffb, &seqState->DStream,
                                         ofDInfo->nextState, ofDInfo->nbBits);    /* <=  8 bits */
            BIT_reloadDStream(&seqState->DStream);
        }
    }
    seqState->prevOffset[0] = prevOffset0;
    seqState->prevOffset[1] = prevOffset1;
    seqState->prevOffset[2] = prevOffset2;
#endif  /* defined(__aarch64__) */

    return seq;
}

/* Whether the decoder checks that every sequence is valid, which only the fuzzers want. */
#if defined(FUZZING_BUILD_MODE_UNSAFE_FOR_PRODUCTION) && defined(FUZZING_ASSERT_VALID_SEQUENCE) && DEBUGLEVEL >= 1
#  define ZSTD_FUZZ_CHECKS 1
#else
#  define ZSTD_FUZZ_CHECKS 0
#endif

#if ZSTD_FUZZ_CHECKS
static int ZSTD_dictionaryIsActive(ZSTD_DCtx const* dctx, BYTE const* prefixStart, BYTE const* oLitEnd)
{
    size_t const windowSize = dctx->fParams.windowSize;
    /* No dictionary used. */
    if (dctx->dictContentEndForFuzzing == NULL) return 0;
    /* Dictionary is our prefix. */
    if (prefixStart == dctx->dictContentBeginForFuzzing) return 1;
    /* Dictionary is not our ext-dict. */
    if (dctx->dictEnd != dctx->dictContentEndForFuzzing) return 0;
    /* Dictionary is not within our window size. */
    if ((size_t)(oLitEnd - prefixStart) >= windowSize) return 0;
    /* Dictionary is active. */
    return 1;
}

static void ZSTD_assertValidSequence(
        ZSTD_DCtx const* dctx,
        BYTE const* op, BYTE const* oend,
        seq_t const seq,
        BYTE const* prefixStart)
{
    if (dctx->isFrameDecompression) {
        size_t const windowSize = dctx->fParams.windowSize;
        size_t const sequenceSize = seq.litLength + seq.matchLength;
        BYTE const* const oLitEnd = op + seq.litLength;
        DEBUGLOG(6, "Checking sequence: litL=%u matchL=%u offset=%u",
                (U32)seq.litLength, (U32)seq.matchLength, (U32)seq.offset);
        assert(op <= oend);
        assert((size_t)(oend - op) >= sequenceSize);
        assert(sequenceSize <= ZSTD_blockSizeMax(dctx));
        if (ZSTD_dictionaryIsActive(dctx, prefixStart, oLitEnd)) {
            size_t const dictSize = (size_t)((char const*)dctx->dictContentEndForFuzzing - (char const*)dctx->dictContentBeginForFuzzing);
            /* Offset must be within the dictionary. */
            assert(seq.offset <= (size_t)(oLitEnd - prefixStart) + dctx->extDictSize);
            assert(seq.offset <= windowSize + dictSize);
        } else {
            /* Offset must be within our window. */
            assert(seq.offset <= windowSize);
        }
    }
}

/* Checks the sequence that was just executed, which ended at out[outIdx]. */
#  define ZSTD_FUZZ_CHECK_SEQUENCE(state, outIdx, seq) \
    ZSTD_assertValidSequence((state)->dctx, (state)->out + (outIdx) - (seq).litLength - (seq).matchLength, \
                             (state)->out + (state)->outEnd, seq, (state)->out)
#else
/* Does nothing, because only the fuzzers check the sequences. */
#  define ZSTD_FUZZ_CHECK_SEQUENCE(state, outIdx, seq) ((void)0)
#endif

/* Output and dictionary positions are size_t indices, so no pointer leaves its buffer.
 * outLimit is at most PTRDIFF_MAX, because it is the difference of two pointers into one buffer.
 * That is below ZSTD_OUTPUT_LIMIT, which leaves room to add the maximum lengths without size_t overflow.
 * Offsets are compared as size_t first; corrupt offsets can be SIZE_MAX.
 * Distances spanning the extDict and prefix (separate objects) are never added, only compared.
 *
 * Literals keep a pointer to save a hot-loop register. It is <= litLimit at each
 * iteration, with WILDCOPY_OVERLENGTH readable bytes after. Short copies advance
 * at most 32 bytes, longer ones check the limit first. The caller checks litEnd. */
#define ZSTD_SEQ_LENGTH_MAX (0x10003 + ((1 << MaxMLBits) - 1))
#define ZSTD_OUTPUT_LIMIT ((size_t)-1 - 2 * ZSTD_SEQ_LENGTH_MAX)

/* The prefetching loop decodes this many sequences ahead of the one that it executes. */
#define ZSTD_PREFETCH_DEPTH 8
/* The size of the queue of decoded sequences. A power of 2 that is larger than ZSTD_PREFETCH_DEPTH. */
#define ZSTD_SEQ_QUEUE_SIZE 16

typedef struct {
    BYTE* out;               /* Beginning of the output prefix. Bytes are addressed as out[outIdx]. */
    size_t outIdx;           /* Current output position */
    /* outLimit is where the fast loop stops writing, and outEnd is where the exact path stops.
     * outLimit <= outEnd. They differ when the literals are stored at the end of the output buffer:
     * outLimit is the first unread literal, so that the loop, which doesn't compare the output to the
     * literals, can't overwrite them. A valid sequence may write over the literals that it consumed,
     * up to outEnd, and the exact path checks that it fits. */
    size_t outLimit;         /* The fast loop must not write at or beyond out[outLimit] */
    size_t outEnd;           /* Nothing may be written at or beyond out[outEnd], the end of the output buffer */

    const BYTE* dictEnd;     /* End of the external history, which is [dictEnd - extDictSize, dictEnd) */
    size_t extDictSize;      /* Must not read beyond this size */
    size_t maxOffset;        /* Maximum valid offset for the current fast phase ((size_t)-1 while dictionary may be active) */
    size_t windowSize;       /* Frame Window_Size, or (size_t)-1 when unchecked */
    size_t outStart;         /* Output index where this block begins */
    U64 decodedSize;         /* Frame bytes decoded before this block */

    const BYTE* litPtr;      /* Next literal to read */
    const BYTE* litLimit;    /* The literals are read in bounds if litPtr <= litLimit, with WILDCOPY_OVERLENGTH bytes to spare */

    seqState_t seqState;
    /* Decoded sequences awaiting execution: declined matches or prefetched ones.
     * queue[head] is the oldest. */
    seq_t queue[ZSTD_SEQ_QUEUE_SIZE];
    int head;
    int queued;
    size_t prefetchPos;      /* The output position after the decoded sequences, relative to out. Only if prefetching. */

    int seqsLeft;            /* The number of sequences that haven't been executed, including the queued ones */

    ZSTD_longOffset_e isLongOffset;
#if ZSTD_FUZZ_CHECKS
    ZSTD_DCtx const* dctx;   /* Only used to check sequences when fuzzing */
#endif

    /* Only used by the caller of the loops, to move the literals out of dst. */
    const BYTE* litEnd;      /* The end of the literals */
    int litsInDst;           /* Whether the literals are stored at the end of the output buffer */
} ZSTD_DecompressSequencesState;

/* Prefetches the match of @p sequence, which will be executed at @p prefetchPos after the output
 * that the sequences before it regenerate.
 * @returns the output position after the sequence */
FORCE_INLINE_TEMPLATE size_t
ZSTD_prefetchMatch(size_t prefetchPos, seq_t const sequence,
                   const BYTE* const prefixStart, const BYTE* const dictEnd)
{
    prefetchPos += sequence.litLength;
    /* The address is computed as an integer, because it is outside of its buffer for a corrupt offset.
     * Converting it to a pointer is implementation-defined, but not undefined, and it is only prefetched.
     * size_t is as wide as a pointer on every target, and C89 has no uintptr_t.
     * Each branch adds its own buffer base, which clang compiles to fewer live registers. */
    if (LIKELY(sequence.offset <= prefetchPos)) {
        size_t const match = (size_t)prefixStart + prefetchPos - sequence.offset;
        PREFETCH_L1((const void*)match);
        PREFETCH_L1((const void*)(match + CACHELINE_SIZE));
    } else {
        size_t const match = (size_t)dictEnd + prefetchPos - sequence.offset;
        PREFETCH_L1((const void*)match);
        PREFETCH_L1((const void*)(match + CACHELINE_SIZE));
    }
    return prefetchPos + sequence.matchLength;
}

/**
 * Copies @p n <= 32 bytes from @p src to @p dst, like memmove(), and never touches anything else.
 * Uses two overlapping fixed-size loads and stores, all of the loads before any of the stores.
 * Needs no function call.
 */
FORCE_INLINE_TEMPLATE void ZSTD_copyUpTo32(BYTE* dst, const BYTE* src, size_t n)
{
    assert(n <= 32);
    if (n >= 16) {
        BYTE head[16], tail[16];
        ZSTD_memcpy(head, src, 16);
        ZSTD_memcpy(tail, src + n - 16, 16);
        ZSTD_memcpy(dst, head, 16);
        ZSTD_memcpy(dst + n - 16, tail, 16);
    } else if (n >= 8) {
        BYTE head[8], tail[8];
        ZSTD_memcpy(head, src, 8);
        ZSTD_memcpy(tail, src + n - 8, 8);
        ZSTD_memcpy(dst, head, 8);
        ZSTD_memcpy(dst + n - 8, tail, 8);
    } else if (n >= 4) {
        BYTE head[4], tail[4];
        ZSTD_memcpy(head, src, 4);
        ZSTD_memcpy(tail, src + n - 4, 4);
        ZSTD_memcpy(dst, head, 4);
        ZSTD_memcpy(dst + n - 4, tail, 4);
    } else if (n > 0) {
        /* The first, middle and last bytes cover 1 to 3 bytes. */
        BYTE const first = src[0], middle = src[n >> 1], last = src[n - 1];
        dst[0] = first;
        dst[n >> 1] = middle;
        dst[n - 1] = last;
    }
}

/**
 * Copies @p n bytes between buffers that don't overlap, and never reads or writes outside of them.
 * Needs no function call. The last 32 byte chunk overlaps the one before it, instead of passing the end.
 */
FORCE_INLINE_TEMPLATE void ZSTD_copyNoOverrun(BYTE* dst, const BYTE* src, size_t n)
{
    if (n >= 32) {
        size_t i;
        for (i = 0; i + 32 < n; i += 32) {
            ZSTD_copy32(dst + i, src + i);
        }
        ZSTD_copy32(dst + n - 32, src + n - 32);
    } else {
        ZSTD_copyUpTo32(dst, src, n);
    }
}

/**
 * Copies [copied, length) from src to dst in 32 byte chunks, which may
 * read & write up to 31 bytes past length.
 *
 * @pre length > copied > 0
 * @pre dst - src >= 32 || dst - src <= -32
 */
FORCE_INLINE_TEMPLATE void
ZSTD_wildcopyNonOverlapping(BYTE* dst, const BYTE* src, size_t copied, size_t length)
{
    ZSTD_STATIC_ASSERT(WILDCOPY_OVERLENGTH >= 32);
    assert(copied > 0 && copied < length);
    do {
        ZSTD_copy32(dst + copied, src + copied);
        copied += 32;
    } while (copied < length);
}

/* Execute a cheap, safe sequence; leave other cases to ZSTD_execSequenceExact().
 * The copies skip bounds checks, using the slack supplied by the caller. The sequence is declined
 * if it ends after outLimit, because then its copies could pass the end of the output. It also declines
 * invalid offsets, extDict matches that continue into the prefix, and long literals that could pass
 * litLimit. Matches that end near the end of the extDict are copied without reading past it.
 * @pre *outIdxPtr <= outLimit <= ZSTD_OUTPUT_LIMIT
 * @pre outLimit + WILDCOPY_OVERLENGTH bytes can be written
 * @pre *litPtr <= litLimit, with WILDCOPY_OVERLENGTH readable bytes after litLimit
 * @returns 0 on success, advancing both positions; 1 if declined, leaving the
 *          positions unchanged. Either case may write within the output slack.
 *
 * On success outIdx <= outLimit, because every copy writes less than WILDCOPY_OVERLENGTH bytes
 * past the end of the sequence. The loop must stop if litPtr > litLimit. The bound is
 * litPtr <= litLimit if litLength > 32 (reads end <= litLimit + 31), else <= litLimit + WILDCOPY_OVERLENGTH.
 * The caller must check for reading past litEnd. */
FORCE_INLINE_TEMPLATE int ZSTD_maybeExecSequence(
    BYTE* const out, size_t* const outIdxPtr, size_t const outLimit,
    const BYTE* const dictEnd, size_t const extDictSize,
    size_t const maxOffset,
    const BYTE** const litPtrPtr, const BYTE* const litLimit,
    seq_t const sequence)
{
    size_t const outIdx = *outIdxPtr;
    const BYTE* const litPtr = *litPtrPtr;

    ZSTD_STATIC_ASSERT(WILDCOPY_OVERLENGTH >= 32);
    ZSTD_STATIC_ASSERT(ZSTD_SEQ_LENGTH_MAX >= 0x10000 + ((1 << MaxLLBits) - 1));
    /* Even the largest outIdx can't wrap when adding both lengths */
    ZSTD_STATIC_ASSERT(ZSTD_OUTPUT_LIMIT + 2 * ZSTD_SEQ_LENGTH_MAX == (size_t)-1);
    ZSTD_STATIC_ASSERT(ZSTD_OUTPUT_LIMIT > 2 * WILDCOPY_OVERLENGTH);

    assert(outIdx <= outLimit);
    assert(outLimit <= ZSTD_OUTPUT_LIMIT);
    assert(litPtr <= litLimit);
    assert(sequence.litLength <= ZSTD_SEQ_LENGTH_MAX);
    assert(sequence.matchLength <= ZSTD_SEQ_LENGTH_MAX);

    {   size_t const litLength = sequence.litLength;
        size_t const matchLength = sequence.matchLength;
        /* None of these wrap, because outIdx <= ZSTD_OUTPUT_LIMIT. */
        size_t const outMatchIdx = outIdx + litLength;
        size_t const outNextIdx = outMatchIdx + matchLength;
        BYTE* const litsDst = out + outIdx;
        BYTE* matchDst;
        const BYTE* matchSrc;

        /* Check the output before any copy. Every copy below writes less than
         * WILDCOPY_OVERLENGTH bytes past outNextIdx, which is why that is the slack. */
        if (UNLIKELY(outNextIdx > outLimit)) {
            return 1;
        }

        /* Copy literals. The first 32 bytes can be copied unconditionally,
         * since the output has room, and litPtr <= litLimit. */
        ZSTD_copy16(litsDst, litPtr);
        if (UNLIKELY(litLength > 16)) {
            ZSTD_copy16(litsDst + 16, litPtr + 16);
        }
        if (UNLIKELY(litLength > 32)) {
            /* Check long literals before forming the match pointer. */
            if (UNLIKELY(litLength > (size_t)(litLimit - litPtr))) {
                return 1;
            }
            matchDst = out + outMatchIdx;
            ZSTD_wildcopyNonOverlapping(litsDst, litPtr, 32, litLength);
        } else {
            matchDst = out + outMatchIdx;
        }

        /* Find the match. Invalid offsets are (size_t)-1, see ZSTD_decodeSequence(). */
        if (UNLIKELY(sequence.offset > outMatchIdx || sequence.offset > maxOffset)) {
            /* The offset reaches before the start of the prefix -> go into extDict,
             * or exceeds Window_Size -> decline to ZSTD_execSequenceExact(). */
            size_t const extDictOffset = sequence.offset - outMatchIdx;
            /* Offset too large -> corruption, leave it to ZSTD_execSequenceExact().
             * Also leave extDict matches that cross into the prefix. */
            if (UNLIKELY(sequence.offset > maxOffset || extDictOffset > extDictSize || matchLength > extDictOffset)) {
                return 1;
            }
            matchSrc = dictEnd - extDictOffset;
            if (UNLIKELY(matchLength + WILDCOPY_OVERLENGTH > extDictOffset)) {
                /* The match ends too close to the end of the extDict to wildcopy it. */
                ZSTD_copyNoOverrun(matchDst, matchSrc, matchLength);
                *outIdxPtr = outNextIdx;
                *litPtrPtr = litPtr + litLength;
                return 0;
            }
        } else {
            /* The match is entirely in the prefix. */
            matchSrc = out + (outMatchIdx - sequence.offset);
        }
#if defined(__aarch64__)
        /* prefetch sequence starting from match that will be used for copy later */
        PREFETCH_L1(matchSrc);
#endif

        /* Copy the match */
        if (UNLIKELY(sequence.offset < matchLength)) {
            /* Overlapping match, which repeats the last `offset` bytes. (Never an extDict match.)
             * Spread the offset to >= 8 bytes, and continue with a wildcopy. */
            BYTE* op = matchDst;
            ZSTD_overlapCopy8(&op, &matchSrc, sequence.offset);
            if (matchLength > 8) {
                ZSTD_wildcopy(op, matchSrc, matchLength - 8, ZSTD_overlap_src_before_dst);
            }
        } else {
            /* The match doesn't overlap itself. The first 32 bytes are read into a temporary buffer
             * before they are written, so this is safe even when offset < 32. If matchLength > 32
             * then offset > 32, so 32 byte chunks don't overlap either. */
            ZSTD_copy32(matchDst, matchSrc);
            if (UNLIKELY(matchLength > 32)) {
                ZSTD_wildcopyNonOverlapping(matchDst, matchSrc, 32, matchLength);
            }
        }

        *outIdxPtr = outNextIdx;
        *litPtrPtr = litPtr + litLength;
        return 0;
    }
}

/* Run until a limit is reached or a sequence is declined and left in the queue.
 * The caller decodes the last sequence, which must not update the FSE states,
 * and checks for reads past litEnd. Keep release builds call-free to retain registers.
 *
 * @p depth is the number of sequences that are decoded ahead of the one that is executed.
 * The regular loop has depth 1, and queues only a declined sequence. The prefetching loop decodes
 * ZSTD_PREFETCH_DEPTH sequences ahead, and prefetches the match of each one that it decodes.
 * The queue stays one short of full until a sequence is declined. Pass a constant, which
 * removes everything that the regular loop doesn't use.
 *
 * @pre queued < depth, seqsLeft - queued >= 2
 * @pre outIdx + WILDCOPY_OVERLENGTH <= outLimit <= ZSTD_OUTPUT_LIMIT
 * @pre litPtr <= litLimit, with WILDCOPY_OVERLENGTH readable bytes after litLimit
 * @post if a sequence was declined, it is at the head of the queue and queued == depth,
 *       otherwise queued <= depth - 1 */
FORCE_INLINE_TEMPLATE void
ZSTD_decompressSequencesLoop_body(ZSTD_DecompressSequencesState* state, int const depth)
{
    /* Local variables & limits. The limits leave room for the wildcopy overwrites. */
    BYTE* const out = state->out;
    size_t outIdx = state->outIdx;
    size_t const outLimit = state->outLimit - WILDCOPY_OVERLENGTH;

    const BYTE* const dictEnd = state->dictEnd;
    size_t const extDictSize = state->extDictSize;
    size_t const maxOffset = state->maxOffset;

    const BYTE* litPtr = state->litPtr;
    const BYTE* const litLimit = state->litLimit;

    seqState_t seqState = state->seqState;
    seq_t* const queue = state->queue;
    int head = state->head;
    int queued = (depth == 1) ? 0 : state->queued;
    size_t prefetchPos = state->prefetchPos;
    /* The number of sequences that we can still decode, which excludes the last one.
     * It is always seqsLeft - queued - 1. */
    int decodable = state->seqsLeft - queued - 1;

    ZSTD_longOffset_e const isLongOffset = state->isLongOffset;

    assert(0 <= state->queued && state->queued < depth);
    assert(outIdx <= outLimit);
    assert(litPtr <= litLimit);
    assert(decodable >= 1);

    /* Fill the queue, so that it is one short of full. */
    while (queued < depth - 1 && decodable > 0) {
        seq_t const sequence = ZSTD_decodeSequence(&seqState, isLongOffset, /* isLastSeq */ 0);
        prefetchPos = ZSTD_prefetchMatch(prefetchPos, sequence, out, dictEnd);
        queue[(head + queued) & (ZSTD_SEQ_QUEUE_SIZE - 1)] = sequence;
        ++queued;
        --decodable;
    }

    /* Invariant at the top of the loop: outIdx <= outLimit and litPtr <= litLimit.
     * Every iteration decodes a sequence, and executes the oldest one, which is the sequence
     * that it decoded if the regular loop. */
    if (depth == 1 || (queued == depth - 1 && decodable > 0)) {
        do {
            seq_t const next = ZSTD_decodeSequence(&seqState, isLongOffset, /* isLastSeq */ 0);
            seq_t sequence = next;
            if (depth > 1) {
                sequence = queue[head];
                prefetchPos = ZSTD_prefetchMatch(prefetchPos, next, out, dictEnd);
                queue[(head + depth - 1) & (ZSTD_SEQ_QUEUE_SIZE - 1)] = next;
            }
            if (UNLIKELY(ZSTD_maybeExecSequence(out, &outIdx, outLimit, dictEnd, extDictSize,
                                                maxOffset, &litPtr, litLimit, sequence))) {
                if (depth == 1) {
                    /* The regular loop doesn't need head anywhere else. Reading it here keeps it out of a register. */
                    state->queue[state->head] = sequence;
                }
                ++queued;
                --decodable;
                break;
            }
            ZSTD_FUZZ_CHECK_SEQUENCE(state, outIdx, sequence);
            if (depth > 1) {
                head = (head + 1) & (ZSTD_SEQ_QUEUE_SIZE - 1);
            }
            if (UNLIKELY(litPtr > litLimit)) {
                /* Too close to the end of the literals. We executed the sequence. */
                --decodable;
                break;
            }
        } while (LIKELY(--decodable > 0));
    }

    state->outIdx = outIdx;
    state->litPtr = litPtr;
    state->seqState = seqState;
    state->queued = queued;
    state->seqsLeft = decodable + queued + 1;
    if (depth > 1) {
        state->head = head;
        state->prefetchPos = prefetchPos;
    }
}

typedef void (*ZSTD_seqLoopFn)(ZSTD_DecompressSequencesState*);

#ifndef ZSTD_FORCE_DECOMPRESS_SEQUENCES_LONG
FORCE_NOINLINE void
DONT_VECTORIZE
ZSTD_decompressSequencesLoop_default(ZSTD_DecompressSequencesState* state)
{
    ZSTD_decompressSequencesLoop_body(state, 1);
}

#  if DYNAMIC_BMI2
FORCE_NOINLINE BMI2_TARGET_ATTRIBUTE void
DONT_VECTORIZE
ZSTD_decompressSequencesLoop_bmi2(ZSTD_DecompressSequencesState* state)
{
    ZSTD_decompressSequencesLoop_body(state, 1);
}
#  else
#    define ZSTD_decompressSequencesLoop_bmi2 ZSTD_decompressSequencesLoop_default
#  endif

#  if DYNAMIC_APXF
FORCE_NOINLINE APXF_TARGET_ATTRIBUTE void
DONT_VECTORIZE
ZSTD_decompressSequencesLoop_apxf(ZSTD_DecompressSequencesState* state)
{
    ZSTD_decompressSequencesLoop_body(state, 1);
}
#  else
#    define ZSTD_decompressSequencesLoop_apxf ZSTD_decompressSequencesLoop_bmi2
#  endif
#endif /* ZSTD_FORCE_DECOMPRESS_SEQUENCES_LONG */

#ifndef ZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT
FORCE_NOINLINE void
DONT_VECTORIZE
ZSTD_decompressSequencesLoop_prefetch_default(ZSTD_DecompressSequencesState* state)
{
    ZSTD_decompressSequencesLoop_body(state, ZSTD_PREFETCH_DEPTH);
}

#  if DYNAMIC_BMI2
FORCE_NOINLINE BMI2_TARGET_ATTRIBUTE void
DONT_VECTORIZE
ZSTD_decompressSequencesLoop_prefetch_bmi2(ZSTD_DecompressSequencesState* state)
{
    ZSTD_decompressSequencesLoop_body(state, ZSTD_PREFETCH_DEPTH);
}
#  else
#    define ZSTD_decompressSequencesLoop_prefetch_bmi2 ZSTD_decompressSequencesLoop_prefetch_default
#  endif

#  if DYNAMIC_APXF
FORCE_NOINLINE APXF_TARGET_ATTRIBUTE void
DONT_VECTORIZE
ZSTD_decompressSequencesLoop_prefetch_apxf(ZSTD_DecompressSequencesState* state)
{
    ZSTD_decompressSequencesLoop_body(state, ZSTD_PREFETCH_DEPTH);
}
#  else
#    define ZSTD_decompressSequencesLoop_prefetch_apxf ZSTD_decompressSequencesLoop_prefetch_bmi2
#  endif
#endif /* ZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT */

/* If only one of the two is compiled, the table only has that one. */
#if defined(ZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT)
#  define ZSTD_decompressSequencesLoop_prefetch_default ZSTD_decompressSequencesLoop_default
#  define ZSTD_decompressSequencesLoop_prefetch_bmi2 ZSTD_decompressSequencesLoop_bmi2
#  define ZSTD_decompressSequencesLoop_prefetch_apxf ZSTD_decompressSequencesLoop_apxf
#elif defined(ZSTD_FORCE_DECOMPRESS_SEQUENCES_LONG)
#  define ZSTD_decompressSequencesLoop_default ZSTD_decompressSequencesLoop_prefetch_default
#  define ZSTD_decompressSequencesLoop_bmi2 ZSTD_decompressSequencesLoop_prefetch_bmi2
#  define ZSTD_decompressSequencesLoop_apxf ZSTD_decompressSequencesLoop_prefetch_apxf
#endif

/* Indexed by [prefetch][cpu], where cpu is 0 for default, 1 for BMI2, and 2 for APXF */
static const ZSTD_seqLoopFn ZSTD_seqLoops[2][3] = {
    { ZSTD_decompressSequencesLoop_default, ZSTD_decompressSequencesLoop_bmi2, ZSTD_decompressSequencesLoop_apxf },
    { ZSTD_decompressSequencesLoop_prefetch_default, ZSTD_decompressSequencesLoop_prefetch_bmi2, ZSTD_decompressSequencesLoop_prefetch_apxf },
};

/**
 * Copies @p n bytes from @p src to @p dst, like memmove(), and never touches anything else.
 */
FORCE_INLINE_TEMPLATE void ZSTD_copyExact(BYTE* dst, const BYTE* src, size_t n)
{
    if (n > 32) {
        ZSTD_memmove(dst, src, n);
    } else {
        ZSTD_copyUpTo32(dst, src, n);
    }
}

/**
 * Copies @p length bytes from @p src to @p dst, byte for byte, never touching anything else.
 * @p src < @p dst, and they may overlap so that the match repeats, like an LZ77 match.
 * The distance between them doubles with each copy, which keeps it to a few memcpy() calls.
 */
static void ZSTD_copyMatchExact(BYTE* dst, const BYTE* src, size_t length)
{
    assert(src < dst);
    if (length <= (size_t)(dst - src)) {
        /* The match doesn't repeat. */
        ZSTD_copyExact(dst, src, length);
        return;
    }
    while (length > 0) {
        size_t const n = MIN(length, (size_t)(dst - src));
        ZSTD_memcpy(dst, src, n);
        dst += n;
        length -= n;
    }
}

/* Check and copy one sequence exactly, including overlapping literals and matches, with the
 * positions of ZSTD_maybeExecSequence(). Used for declined sequences, and for the last sequence
 * of a block when ZSTD_execOneSequence() can't execute it inline.
 * Unlike the outLimit of ZSTD_maybeExecSequence(), which stops the fast loop early, @p outEnd is the end of
 * the output buffer, and the unread in-dst literals don't lower it.
 * With in-dst literals, corrupt sequences may overwrite unread literals. That always ends in an
 * error: outIdx + unread literals starts <= outEnd and never decreases, and the output passes
 * the literals exactly when it exceeds outEnd. Then the last literals don't fit,
 * and ZSTD_decompressSequences() returns dstSize_tooSmall.
 * @pre *outIdxPtr <= outEnd <= ZSTD_OUTPUT_LIMIT
 * @returns 0 on success, advancing both positions, or an error, leaving the positions unchanged. */
FORCE_NOINLINE size_t
ZSTD_execSequenceExact(BYTE* const out, size_t* const outIdxPtr, size_t const outEnd,
                       const BYTE* const dictEnd, size_t const extDictSize,
                       size_t const windowSize, size_t const outStart, U64 const decodedSize,
                       const BYTE** const litPtrPtr, const BYTE* const litEnd,
                       seq_t const sequence)
{
    size_t const outIdx = *outIdxPtr;
    const BYTE* const litPtr = *litPtrPtr;
    size_t const litLength = sequence.litLength;
    size_t const matchLength = sequence.matchLength;
    size_t const offset = sequence.offset;
    /* The match is copied to out[matchIdx], which is also the size of the prefix at that point. */
    size_t matchIdx;

    assert(outIdx <= outEnd && outEnd <= ZSTD_OUTPUT_LIMIT);

    RETURN_ERROR_IF(litLength > (size_t)(litEnd - litPtr), corruption_detected, "try to read beyond literal buffer");
    RETURN_ERROR_IF(litLength + matchLength > outEnd - outIdx, dstSize_tooSmall, "sequence doesn't fit in dst");
    /* Doesn't wrap, because the lengths fit in the output. */
    matchIdx = outIdx + litLength;
    RETURN_ERROR_IF(offset == 0 || (offset > matchIdx && offset - matchIdx > extDictSize), corruption_detected, "invalid offset");
    if (windowSize != (size_t)-1 && offset > windowSize) {
        U64 const framePos = decodedSize + (U64)(matchIdx - outStart);
        RETURN_ERROR_IF(framePos >= (U64)windowSize, corruption_detected, "offset exceeds Window_Size");
    }

    ZSTD_copyExact(out + outIdx, litPtr, litLength);

    if (offset <= matchIdx) {
        ZSTD_copyMatchExact(out + matchIdx, out + (matchIdx - offset), matchLength);
    } else {
        /* The match starts in the extDict, which ends at dictEnd, and may continue into the prefix. */
        size_t const extDictLength = offset - matchIdx;
        size_t const n = MIN(matchLength, extDictLength);
        ZSTD_copyExact(out + matchIdx, dictEnd - extDictLength, n);
        ZSTD_copyMatchExact(out + matchIdx + n, out, matchLength - n);
    }
    *litPtrPtr = litPtr + litLength;
    *outIdxPtr = matchIdx + matchLength;
    return 0;
}

/* Executes @p sequence at the output position, outside of the fast loop.
 * The loop never decodes the last sequence of a block, so that one is tried with the limits that
 * ZSTD_runFastPhase() left in the state, and the fast loop's executor, which saves a call to
 * ZSTD_execSequenceExact(). That function checks and copies everything else, and the sequences that
 * the loop declined.
 * @return 0, or an error */
FORCE_INLINE_TEMPLATE size_t
ZSTD_execOneSequence(ZSTD_DecompressSequencesState* state, seq_t const sequence)
{
    size_t outIdx = state->outIdx;
    if (state->seqsLeft == 1 && outIdx + WILDCOPY_OVERLENGTH <= state->outLimit && state->litPtr <= state->litLimit
        && !ZSTD_maybeExecSequence(state->out, &outIdx, state->outLimit - WILDCOPY_OVERLENGTH, state->dictEnd, state->extDictSize,
                                   state->maxOffset, &state->litPtr, state->litLimit, sequence)) {
        state->outIdx = outIdx;
        RETURN_ERROR_IF(state->litPtr > state->litEnd, corruption_detected, "try to read beyond literal buffer");
    } else {
        size_t const err = ZSTD_execSequenceExact(state->out, &state->outIdx, state->outEnd,
                                                  state->dictEnd, state->extDictSize,
                                                  state->windowSize, state->outStart, state->decodedSize,
                                                  &state->litPtr, state->litEnd, sequence);
        assert(!ZSTD_FUZZ_CHECKS || !ZSTD_isError(err));
        FORWARD_IF_ERROR(err, "");
    }
    ZSTD_FUZZ_CHECK_SEQUENCE(state, state->outIdx, sequence);
    return 0;
}

/* The fast loop reads past the literals, and nothing follows literals that are stored in dst.
 * So once fewer than ZSTD_LITBUFFER_SIZE of them remain, moves them to litBuffer, which pads them. */
static void ZSTD_moveLiteralTail(ZSTD_DCtx* dctx, ZSTD_DecompressSequencesState* state)
{
    size_t remaining;
    if (!state->litsInDst) return;
    remaining = (size_t)(state->litEnd - state->litPtr);
    if (remaining >= ZSTD_LITBUFFER_SIZE) return;
    ZSTD_memcpy(dctx->litBuffer, state->litPtr, remaining);
    ZSTD_memset(dctx->litBuffer + remaining, 0, WILDCOPY_OVERLENGTH);
    state->litPtr = dctx->litBuffer;
    state->litEnd = state->litPtr + remaining;
    state->litsInDst = 0;
}

/* The fast phase of ZSTD_decompressSequences(): runs the fast loop for as long as it makes progress.
 *
 * In-dst literals constrain the output limit to the first unread literal. The gap
 * shrinks by matchLength each sequence and stays nonnegative for a valid block.
 * When the loop stops at that limit, the literals it consumed advance the limit,
 * so the loop is run again, after the tail of the literals moves to litBuffer.
 * Leaves the limits that it used in the state, even if the loop can't run, for ZSTD_execOneSequence().
 * @return 0, or an error if the sequences read past the literals */
DONT_VECTORIZE
static size_t
ZSTD_runFastPhase(ZSTD_DCtx* dctx, ZSTD_DecompressSequencesState* state, ZSTD_seqLoopFn seqLoop,
                  int const queueDepth)
{
    for (;;) {
        int const seqsLeft = state->seqsLeft;
        size_t outLimitNow = state->outEnd;

        if (state->windowSize != (size_t)-1 && state->decodedSize < (U64)state->windowSize) {
            size_t const rem = state->windowSize - (size_t)state->decodedSize;
            if (rem < state->outEnd - state->outStart) {
                size_t const windowCrossIdx = state->outStart + rem;
                if (state->outIdx < windowCrossIdx) {
                    outLimitNow = windowCrossIdx;
                    state->maxOffset = (size_t)-1;
                } else {
                    state->maxOffset = state->windowSize;
                }
            } else {
                state->maxOffset = (size_t)-1;
            }
        } else {
            state->maxOffset = state->windowSize;
        }

        ZSTD_moveLiteralTail(dctx, state);
        if (state->litsInDst) {
            outLimitNow = MIN(outLimitNow, (size_t)(state->litPtr - state->out));
        }
        state->outLimit = outLimitNow;
        state->litLimit = state->litsInDst ? state->litEnd - ZSTD_LITBUFFER_SIZE : state->litEnd;

        if (state->queued >= queueDepth || seqsLeft - state->queued < 2
            || outLimitNow < state->outIdx + WILDCOPY_OVERLENGTH) {
            return 0;
        }
        seqLoop(state);
        /* Short literal runs can pass litEnd into the readable padding. */
        RETURN_ERROR_IF(state->litPtr > state->litEnd, corruption_detected, "try to read beyond literal buffer");
        if (state->seqsLeft == seqsLeft) return 0;
    }
}

/* Decodes and executes the sequences of a block, then copies the last literals.
 * Runs the fast loop whenever it can make progress. The last sequence, which the loop
 * doesn't decode, takes the fast path if it is cheap and safe. ZSTD_execSequenceExact()
 * executes the sequences that the loop declines, and the others.
 * The regular and the prefetching loops share the queue of decoded sequences. */
DONT_VECTORIZE
static size_t
ZSTD_decompressSequences(ZSTD_DCtx* dctx, void* dst, size_t maxDstSize,
                   const void* seqStart, size_t seqSize, int nbSeq,
                   const ZSTD_longOffset_e isLongOffset, int const usePrefetch)
{
    BYTE* const ostart = (BYTE*)dst;
    BYTE* const oend = (BYTE*)ZSTD_maybeNullPtrAdd(ostart, (ptrdiff_t)maxDstSize);
    BYTE* op = ostart;
    const BYTE* litPtr = dctx->litPtr;
    const BYTE* litEnd = litPtr + dctx->litSize;
    const BYTE* const prefixStart = (const BYTE*)(dctx->prefixStart);
    const BYTE* const dictEnd = (const BYTE*)(dctx->dictEnd);
    DEBUGLOG(5, "ZSTD_decompressSequences: nbSeq = %d", nbSeq);

    ZSTD_STATIC_ASSERT(ZSTD_LITBUFFER_SIZE >= 2 * WILDCOPY_OVERLENGTH);
    assert((dctx->litBufferLocation != ZSTD_in_dst) || litEnd == oend);

    /* Regen sequences */
    if (nbSeq) {
        ZSTD_DecompressSequencesState state;
        int const cpu = ZSTD_DCtx_get_apxf(dctx) ? 2 : (ZSTD_USE_BMI2(ZSTD_DCtx_get_bmi2(dctx)) != 0);
        ZSTD_seqLoopFn const seqLoop = ZSTD_seqLoops[usePrefetch != 0][cpu];
        /* The number of decoded sequences that are queued before one is executed */
        int const queueDepth = usePrefetch ? ZSTD_PREFETCH_DEPTH : 1;
        size_t const prefixSize = (size_t)(ostart - prefixStart);
        /* The index of the start of the output, and of its end */
        size_t const outStart = prefixSize;
        size_t const outLimit = (size_t)(oend - prefixStart);
        size_t const extDictSize = dctx->extDictSize;

        ZSTD_STATIC_ASSERT(sizeof(ptrdiff_t) <= sizeof(size_t));  /* so PTRDIFF_MAX < ZSTD_OUTPUT_LIMIT */
        assert(dctx->litSize <= ZSTD_BLOCKSIZE_MAX);
        assert(dst != NULL && prefixStart != NULL && prefixStart <= ostart);
        assert(outStart <= outLimit && outLimit <= ZSTD_OUTPUT_LIMIT);

        dctx->fseEntropy = 1;
        { U32 i; for (i = 0; i < ZSTD_REP_NUM; i++) state.seqState.prevOffset[i] = dctx->entropy.rep[i]; }
        RETURN_ERROR_IF(
            ERR_isError(BIT_initDStream(&state.seqState.DStream, seqStart, seqSize)),
            corruption_detected, "");
        ZSTD_initFseState(&state.seqState.stateLL, &state.seqState.DStream, dctx->LLTptr);
        ZSTD_initFseState(&state.seqState.stateOffb, &state.seqState.DStream, dctx->OFTptr);
        ZSTD_initFseState(&state.seqState.stateML, &state.seqState.DStream, dctx->MLTptr);

        /* Address prefixStart through the writable output pointer. */
        state.out = ostart - outStart;
        state.outIdx = outStart;
        state.outStart = outStart;
        state.decodedSize = dctx->decodedSize;
        state.windowSize = (dctx->isFrameDecompression && dctx->fParams.windowSize < (U64)(size_t)-1)
                         ? (size_t)dctx->fParams.windowSize
                         : (size_t)-1;
        state.maxOffset = state.windowSize;
        state.dictEnd = dictEnd;
        state.extDictSize = extDictSize;
        state.litPtr = litPtr;
        state.litEnd = litEnd;
        state.litsInDst = (dctx->litBufferLocation == ZSTD_in_dst);
        state.head = 0;
        state.queued = 0;
        state.prefetchPos = outStart;
        state.seqsLeft = nbSeq;
        state.isLongOffset = isLongOffset;
#if ZSTD_FUZZ_CHECKS
        state.dctx = dctx;
#endif
        state.outEnd = outLimit;

        while (state.seqsLeft > 0) {
            FORWARD_IF_ERROR(ZSTD_runFastPhase(dctx, &state, seqLoop, queueDepth), "");

            /* Decode a sequence if the queue has room. The regular decoder executes it right away,
             * as it queues only a sequence that the fast loop declined. */
            if (state.seqsLeft > state.queued && state.queued < queueDepth) {
                seq_t const next = ZSTD_decodeSequence(&state.seqState, isLongOffset, state.seqsLeft - state.queued == 1);
                if (usePrefetch) {
                    state.prefetchPos = ZSTD_prefetchMatch(state.prefetchPos, next, state.out, dictEnd);
                }
                if (queueDepth == 1) {
                    FORWARD_IF_ERROR(ZSTD_execOneSequence(&state, next), "");
                    --state.seqsLeft;
                    continue;
                }
                state.queue[(state.head + state.queued) & (ZSTD_SEQ_QUEUE_SIZE - 1)] = next;
                ++state.queued;
            }
            /* Execute the oldest queued sequence when the queue is full or holds the rest of the block. */
            if (state.queued == queueDepth || state.queued == state.seqsLeft) {
                FORWARD_IF_ERROR(ZSTD_execOneSequence(&state, state.queue[state.head]), "");
                state.head = (state.head + 1) & (ZSTD_SEQ_QUEUE_SIZE - 1);
                --state.queued;
                --state.seqsLeft;
            }
        }

        /* check if reached exact end */
        RETURN_ERROR_IF(!BIT_endOfDStream(&state.seqState.DStream), corruption_detected, "");
        /* save reps for next block */
        { U32 i; for (i=0; i<ZSTD_REP_NUM; i++) dctx->entropy.rep[i] = (U32)(state.seqState.prevOffset[i]); }
        op = state.out + state.outIdx;
        litPtr = state.litPtr;
        litEnd = state.litEnd;
    }

    /* last literal segment */
    {   size_t const lastLLSize = (size_t)(litEnd - litPtr);
        DEBUGLOG(6, "copy last literals : %u", (U32)lastLLSize);
        RETURN_ERROR_IF(lastLLSize > (size_t)(oend-op), dstSize_tooSmall, "");
        if (op != NULL) {
            /* In-dst literals may overlap the destination. */
            ZSTD_memmove(op, litPtr, lastLLSize);
            op += lastLLSize;
    }   }

    DEBUGLOG(6, "decoded block of size %u bytes", (U32)(op - ostart));
    return (size_t)(op - ostart);
}

/**
 * @returns The total size of the history referenceable by zstd, including
 * both the prefix and the extDict. At @p op any offset larger than this
 * is invalid.
 */
static size_t ZSTD_totalHistorySize(const ZSTD_DCtx* dctx, const void* dst, size_t blockSizeMax)
{
    /* With no room, dst may be unrelated to prefixStart: only the extDict is referenceable.
     * The prefix and extDict are separate objects, so their sizes are added as size_t. */
    size_t const prefixSize = blockSizeMax == 0 ? 0 : ZSTD_segmentSize(dst, dctx->prefixStart) + blockSizeMax;
    return prefixSize + dctx->extDictSize;
}

typedef struct {
    unsigned longOffsetShare;
    unsigned maxNbAdditionalBits;
} ZSTD_OffsetInfo;

/* ZSTD_getOffsetInfo() :
 * condition : offTable must be valid
 * @return : "share" of long offsets (arbitrarily defined as > (1<<23))
 *           compared to maximum possible of (1<<OffFSELog),
 *           as well as the maximum number additional bits required.
 */
static ZSTD_OffsetInfo
ZSTD_getOffsetInfo(const ZSTD_seqSymbol* offTable, int nbSeq)
{
    ZSTD_OffsetInfo info = {0, 0};
    /* If nbSeq == 0, then the offTable is uninitialized, but we have
     * no sequences, so both values should be 0.
     */
    if (nbSeq != 0) {
        const void* ptr = offTable;
        U32 const tableLog = ((const ZSTD_seqSymbol_header*)ptr)[0].tableLog;
        const ZSTD_seqSymbol* table = offTable + 1;
        U32 const max = 1 << tableLog;
        U32 u;
        DEBUGLOG(5, "ZSTD_getLongOffsetsShare: (tableLog=%u)", tableLog);

        assert(max <= (1 << OffFSELog));  /* max not too large */
        for (u=0; u<max; u++) {
            info.maxNbAdditionalBits = MAX(info.maxNbAdditionalBits, table[u].nbAdditionalBits);
            if (table[u].nbAdditionalBits > 22) info.longOffsetShare += 1;
        }

        assert(tableLog <= OffFSELog);
        info.longOffsetShare <<= (OffFSELog - tableLog);  /* scale to OffFSELog */
    }

    return info;
}

/**
 * @returns The maximum offset we can decode in one read of our bitstream, without
 * reloading more bits in the middle of the offset bits read. Any offsets larger
 * than this must use the long offset decoder.
 */
static size_t ZSTD_maxShortOffset(void)
{
    if (MEM_64bits()) {
        /* We can decode any offset without reloading bits.
         * This might change if the max window size grows.
         */
        ZSTD_STATIC_ASSERT(ZSTD_WINDOWLOG_MAX <= 31);
        return (size_t)-1;
    } else {
        /* The maximum offBase is (1 << (STREAM_ACCUMULATOR_MIN + 1)) - 1.
         * This offBase would require STREAM_ACCUMULATOR_MIN extra bits.
         * Then we have to subtract ZSTD_REP_NUM to get the maximum possible offset.
         */
        size_t const maxOffbase = ((size_t)1 << (STREAM_ACCUMULATOR_MIN + 1)) - 1;
        size_t const maxOffset = maxOffbase - ZSTD_REP_NUM;
        assert(ZSTD_highbit32((U32)maxOffbase) == STREAM_ACCUMULATOR_MIN);
        return maxOffset;
    }
}

size_t
ZSTD_decompressBlock_internal(ZSTD_DCtx* dctx,
                              void* dst, size_t dstCapacity,
                        const void* src, size_t srcSize)
{   /* blockType == blockCompressed */
    const BYTE* ip = (const BYTE*)src;
    DEBUGLOG(5, "ZSTD_decompressBlock_internal (cSize : %u)", (unsigned)srcSize);

    /* Note : the wording of the specification
     * allows compressed block to be sized exactly ZSTD_blockSizeMax(dctx).
     * This generally does not happen, as it makes little sense,
     * since an uncompressed block would feature same size and have no decompression cost.
     * Also, note that decoder from reference libzstd before < v1.5.4
     * would consider this edge case as an error.
     * As a consequence, avoid generating compressed blocks of size ZSTD_blockSizeMax(dctx)
     * for broader compatibility with the deployed ecosystem of zstd decoders */
    RETURN_ERROR_IF(srcSize > ZSTD_blockSizeMax(dctx), srcSize_wrong, "");

    /* Decode literals section */
    {   size_t const litCSize = ZSTD_decodeLiteralsBlock(dctx, src, srcSize, dst, dstCapacity);
        DEBUGLOG(5, "ZSTD_decodeLiteralsBlock : cSize=%u, nbLiterals=%zu", (U32)litCSize, dctx->litSize);
        if (ZSTD_isError(litCSize)) return litCSize;
        ip += litCSize;
        srcSize -= litCSize;
    }

    /* Build Decoding Tables */
    {
        /* Compute the maximum block size, which must also work when !frame and fParams are unset.
         * Additionally, take the min with dstCapacity to ensure that the totalHistorySize fits in a size_t.
         */
        size_t const blockSizeMax = MIN(dstCapacity, ZSTD_blockSizeMax(dctx));
        size_t const totalHistorySize = ZSTD_totalHistorySize(dctx, dst, blockSizeMax);
        /* isLongOffset must be true if there are long offsets.
         * Offsets are long if they are larger than ZSTD_maxShortOffset().
         * We don't expect that to be the case in 64-bit mode.
         *
         * We check here to see if our history is large enough to allow long offsets.
         * If it isn't, then we can't possible have (valid) long offsets. If the offset
         * is invalid, then it is okay to read it incorrectly.
         *
         * If isLongOffsets is true, then we will later check our decoding table to see
         * if it is even possible to generate long offsets.
         */
        ZSTD_longOffset_e isLongOffset = (ZSTD_longOffset_e)(MEM_32bits() && (totalHistorySize > ZSTD_maxShortOffset()));
        /* These macros control at build-time which decompressor implementation
         * we use. If neither is defined, we do some inspection and dispatch at
         * runtime.
         */
#if !defined(ZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT) && \
    !defined(ZSTD_FORCE_DECOMPRESS_SEQUENCES_LONG)
        int usePrefetchDecoder = dctx->ddictIsCold;
#else
        /* Set to 1 to avoid computing offset info if we don't need to.
         * Otherwise this value is ignored.
         */
        int usePrefetchDecoder = 1;
#endif
        int nbSeq;
        size_t const seqHSize = ZSTD_decodeSeqHeaders(dctx, &nbSeq, ip, srcSize);
        if (ZSTD_isError(seqHSize)) return seqHSize;
        ip += seqHSize;
        srcSize -= seqHSize;

        RETURN_ERROR_IF((dst == NULL || dstCapacity == 0) && nbSeq > 0, dstSize_tooSmall, "NULL not handled");

        /* If we could potentially have long offsets, or we might want to use the prefetch decoder,
         * compute information about the share of long offsets, and the maximum nbAdditionalBits.
         * NOTE: could probably use a larger nbSeq limit
         */
        if (isLongOffset || (!usePrefetchDecoder && (totalHistorySize > (1u << 24)) && (nbSeq > 8))) {
            ZSTD_OffsetInfo const info = ZSTD_getOffsetInfo(dctx->OFTptr, nbSeq);
            if (isLongOffset && info.maxNbAdditionalBits <= STREAM_ACCUMULATOR_MIN) {
                /* If isLongOffset, but the maximum number of additional bits that we see in our table is small
                 * enough, then we know it is impossible to have too long an offset in this block, so we can
                 * use the regular offset decoder.
                 */
                isLongOffset = ZSTD_lo_isRegularOffset;
            }
            if (!usePrefetchDecoder) {
                U32 const minShare = MEM_64bits() ? 7 : 20; /* heuristic values, correspond to 2.73% and 7.81% */
                usePrefetchDecoder = (info.longOffsetShare >= minShare);
            }
        }

        dctx->ddictIsCold = 0;

#if defined(ZSTD_FORCE_DECOMPRESS_SEQUENCES_SHORT)
        usePrefetchDecoder = 0;
#endif
        return ZSTD_decompressSequences(dctx, dst, dstCapacity, ip, srcSize, nbSeq, isLongOffset, usePrefetchDecoder);
    }
}


void ZSTD_checkContinuity(ZSTD_DCtx* dctx, const void* dst, size_t dstSize)
{
    if (dst != dctx->previousDstEnd && dstSize > 0) {   /* not contiguous */
        /* The old prefix becomes the extDict. */
        size_t const prefixSize = ZSTD_segmentSize(dctx->previousDstEnd, dctx->prefixStart);
        dctx->dictEnd = dctx->previousDstEnd;
        dctx->extDictSize = prefixSize;
        dctx->prefixStart = dst;
        dctx->previousDstEnd = dst;
    }
    /* The external dictionary and current prefix share the frame window.
     * After a wrap the extDict can alias dst, so the prefix or in-dst literals overwrite it.
     * Retaining a full extDictSize could let corrupt offsets read those overwritten bytes.
     * decodedSize > 0 ensures the frame header has initialized windowSize.
     * Only kicks in after decoding windowSize bytes because the entire dictionary is
     * valid as long as a single byte of the dictionary is in the window.
     */
    if (dstSize > 0 && dctx->isFrameDecompression && dctx->decodedSize > 0 && dctx->decodedSize >= dctx->fParams.windowSize) {
        size_t const prefixSize = ZSTD_segmentSize(dctx->previousDstEnd, dctx->prefixStart);
        U64 const maxExtDictSize = prefixSize < dctx->fParams.windowSize ? dctx->fParams.windowSize - prefixSize : 0;
        dctx->extDictSize = (size_t)MIN((U64)dctx->extDictSize, maxExtDictSize);
    }
}


size_t ZSTD_decompressBlock_deprecated(ZSTD_DCtx* dctx,
                                       void* dst, size_t dstCapacity,
                                 const void* src, size_t srcSize)
{
    size_t dSize;
    dctx->isFrameDecompression = 0;
    ZSTD_checkContinuity(dctx, dst, dstCapacity);
    dSize = ZSTD_decompressBlock_internal(dctx, dst, dstCapacity, src, srcSize);
    FORWARD_IF_ERROR(dSize, "");
    /* No output means no new history; dst may be NULL. */
    if (dSize != 0)
        dctx->previousDstEnd = (char*)dst + dSize;
    return dSize;
}


/* NOTE: Must just wrap ZSTD_decompressBlock_deprecated() */
size_t ZSTD_decompressBlock(ZSTD_DCtx* dctx,
                            void* dst, size_t dstCapacity,
                      const void* src, size_t srcSize)
{
    return ZSTD_decompressBlock_deprecated(dctx, dst, dstCapacity, src, srcSize);
}
