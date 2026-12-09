/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */

/**
 * This fuzz target performs a zstd round-trip test (compress & decompress),
 * compares the result with the original, and calls abort() on corruption.
 */

#include <stddef.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include "common/cpu.h"
#include "common/huf.h"
#include "fuzz_helpers.h"
#include "fuzz_data_producer.h"

int LLVMFuzzerTestOneInput(const uint8_t *src, size_t size)
{
    FUZZ_dataProducer_t *producer = FUZZ_dataProducer_create(src, size);
    /* Select random parameters: #streams, X1 or X2 decoding, bmi2 */
    int const streams = FUZZ_dataProducer_int32Range(producer, 0, 1);
    int const symbols = FUZZ_dataProducer_int32Range(producer, 0, 1);
    int const flags = 0
        | (ZSTD_cpuid_bmi2(ZSTD_cpuid()) && FUZZ_dataProducer_int32Range(producer, 0, 1) ? HUF_flags_bmi2 : 0)
        | (FUZZ_dataProducer_int32Range(producer, 0, 1) ? HUF_flags_optimalDepth : 0)
        | (FUZZ_dataProducer_int32Range(producer, 0, 1) ? HUF_flags_preferRepeat : 0)
        | (FUZZ_dataProducer_int32Range(producer, 0, 1) ? HUF_flags_suspectUncompressible : 0)
        | (FUZZ_dataProducer_int32Range(producer, 0, 1) ? HUF_flags_disableAsm : 0)
        | (FUZZ_dataProducer_int32Range(producer, 0, 1) ? HUF_flags_disableFast : 0);
    /* Select a random cBufSize - it may be too small */
    size_t const dBufSize = FUZZ_dataProducer_uint32Range(producer, 0, 8 * size + 500);
    size_t const maxTableLog = FUZZ_dataProducer_uint32Range(producer, 1, HUF_TABLELOG_ABSOLUTEMAX);
    HUF_DTable* dt = (HUF_DTable*)FUZZ_malloc(HUF_DTABLE_SIZE(maxTableLog) * sizeof(HUF_DTable));
    size_t const wkspSize = HUF_WORKSPACE_SIZE;
    void* wksp = FUZZ_malloc(wkspSize);
    void* dBuf = FUZZ_malloc(dBufSize);
    void* refBuf = FUZZ_malloc(dBufSize);
    HUF_DTable* refDt = (HUF_DTable*)FUZZ_malloc(HUF_DTABLE_SIZE(maxTableLog) * sizeof(HUF_DTable));
    dt[0] = maxTableLog * 0x01000001;
    refDt[0] = maxTableLog * 0x01000001;
    size = FUZZ_dataProducer_remainingBytes(producer);

    if (symbols == 0) {
        size_t const err = HUF_readDTableX1_wksp(dt, src, size, wksp, wkspSize, flags);
        if (ZSTD_isError(err))
            goto _out;
    } else {
        size_t const err = HUF_readDTableX2_wksp(dt, src, size, wksp, wkspSize, flags);
        if (ZSTD_isError(err))
            goto _out;
    }
    {   size_t const result = streams == 0
            ? HUF_decompress1X_usingDTable(dBuf, dBufSize, src, size, dt, flags)
            : HUF_decompress4X_usingDTable(dBuf, dBufSize, src, size, dt, flags);
        /* Every decoder must agree with the traditional X1 decoder, including
         * on whether the stream is exactly consumed. */
        size_t const err = HUF_readDTableX1_wksp(refDt, src, size, wksp, wkspSize, 0);
        if (!ZSTD_isError(err)) {
            int const refFlags = HUF_flags_disableFast | HUF_flags_disableAsm;
            size_t const ref = streams == 0
                ? HUF_decompress1X_usingDTable(refBuf, dBufSize, src, size, refDt, refFlags)
                : HUF_decompress4X_usingDTable(refBuf, dBufSize, src, size, refDt, refFlags);
            FUZZ_ASSERT(ZSTD_isError(result) == ZSTD_isError(ref));
            if (!ZSTD_isError(ref)) {
                FUZZ_ASSERT(result == ref);
                FUZZ_ASSERT(!memcmp(dBuf, refBuf, ref));
            }
        }
    }

_out:
    free(refDt);
    free(refBuf);
    free(dt);
    free(wksp);
    free(dBuf);
    FUZZ_dataProducer_free(producer);
    return 0;
}
