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
 * This fuzz target attempts to decompress the fuzzed data with the streaming
 * decompression function to ensure the decompressor never crashes, and checks
 * that single-chunk and multi-chunk streaming agree on accept/reject and output
 * for the same decompression parameters.
 */

#define ZSTD_STATIC_LINKING_ONLY

#include <stddef.h>
#include <stdlib.h>
#include <stdio.h>
#include "fuzz_helpers.h"
#include "zstd.h"
#include "fuzz_data_producer.h"

static ZSTD_DStream *dstream = NULL;
uint32_t seed;

static void configureDStream(ZSTD_DStream* dctx,
                             int windowLogMax,
                             int maxBlockSize,
                             int forceIgnoreChecksum,
                             int stableOutBuffer)
{
    FUZZ_ZASSERT(ZSTD_DCtx_reset(dctx, ZSTD_reset_session_and_parameters));
    if (windowLogMax != 0) {
        FUZZ_ZASSERT(ZSTD_DCtx_setParameter(dctx, ZSTD_d_windowLogMax, windowLogMax));
    }
    if (maxBlockSize != 0) {
        FUZZ_ZASSERT(ZSTD_DCtx_setParameter(dctx, ZSTD_d_maxBlockSize, maxBlockSize));
    }
    if (forceIgnoreChecksum != 0) {
        FUZZ_ZASSERT(ZSTD_DCtx_setParameter(dctx, ZSTD_d_forceIgnoreChecksum, 1));
    }
    if (stableOutBuffer != 0) {
        FUZZ_ZASSERT(ZSTD_DCtx_setParameter(dctx, ZSTD_d_stableOutBuffer, 1));
    }
}

static ZSTD_outBuffer makeOutBuffer(FUZZ_dataProducer_t *producer, void* buf, size_t bufSize)
{
  ZSTD_outBuffer buffer = { buf, 0, 0 };

  if (FUZZ_dataProducer_empty(producer)) {
    buffer.size = bufSize;
  } else {
    buffer.size = (FUZZ_dataProducer_uint32Range(producer, 0, bufSize));
  }
  FUZZ_ASSERT(buffer.size <= bufSize);

  if (buffer.size == 0) {
    buffer.dst = NULL;
  }

  return buffer;
}

static ZSTD_inBuffer makeInBuffer(const uint8_t **src, size_t *size,
                                  FUZZ_dataProducer_t *producer)
{
  ZSTD_inBuffer buffer = { *src, 0, 0 };

  FUZZ_ASSERT(*size > 0);
  if (FUZZ_dataProducer_empty(producer)) {
    buffer.size = *size;
  } else {
    buffer.size = (FUZZ_dataProducer_uint32Range(producer, 0, *size));
  }
  FUZZ_ASSERT(buffer.size <= *size);
  *src += buffer.size;
  *size -= buffer.size;

  if (buffer.size == 0) {
    buffer.src = NULL;
  }

  return buffer;
}

int LLVMFuzzerTestOneInput(const uint8_t *src, size_t size)
{
    /* Give a random portion of src data to the producer, to use for
    parameter generation. The rest will be used for (de)compression */
    FUZZ_dataProducer_t *producer = FUZZ_dataProducer_create(src, size);
    int stableOutBuffer;
    int windowLogMax;
    int maxBlockSize;
    int forceIgnoreChecksum;
    const uint8_t* srcOrig;
    size_t origSize;
    ZSTD_outBuffer out;
    uint8_t* buf;
    uint8_t* singleBuf = NULL;
    size_t bufSize;
    size_t multiOutPos = 0;
    size_t multiRc = 0;
    int multiErr = 0;
    int multiTruncated = 0;

    size = FUZZ_dataProducer_reserveDataPrefix(producer);
    srcOrig = src;
    origSize = size;
    bufSize = MAX(10 * size, ZSTD_BLOCKSIZE_MAX);

    /* Allocate all buffers and contexts if not already allocated */
    buf = (uint8_t*)FUZZ_malloc(bufSize);

    if (!dstream) {
        dstream = ZSTD_createDStream();
        FUZZ_ASSERT(dstream);
    }

    stableOutBuffer = FUZZ_dataProducer_uint32Range(producer, 0, 10) == 5;
    /* Cap fuzzed windowLogMax to 20 (1 MiB) so crafted headers cannot OOM the fuzzer. */
    windowLogMax = FUZZ_dataProducer_uint32Range(producer, 0, 1)
        ? (int)FUZZ_dataProducer_uint32Range(producer, ZSTD_WINDOWLOG_MIN, 20)
        : 0;
    maxBlockSize = FUZZ_dataProducer_uint32Range(producer, 0, 1)
        ? (int)FUZZ_dataProducer_uint32Range(producer, ZSTD_BLOCKSIZE_MAX_MIN, ZSTD_BLOCKSIZE_MAX)
        : 0;
    forceIgnoreChecksum = FUZZ_dataProducer_uint32Range(producer, 0, 1);

    configureDStream(dstream, windowLogMax, maxBlockSize, forceIgnoreChecksum, stableOutBuffer);

    if (stableOutBuffer) {
        out.dst = buf;
        out.size = bufSize;
        out.pos = 0;
    } else {
        out = makeOutBuffer(producer, buf, bufSize);
    }

    while (size > 0) {
        ZSTD_inBuffer in = makeInBuffer(&src, &size, producer);
        do {
            size_t const prevOutPos = out.pos;
            multiRc = ZSTD_decompressStream(dstream, &out, &in);
            if (ZSTD_isError(multiRc)) {
                ZSTD_ErrorCode const code = ZSTD_getErrorCode(multiRc);
                if (code == ZSTD_error_noForwardProgress_inputEmpty
                    || code == ZSTD_error_noForwardProgress_destFull) {
                    multiTruncated = 1;
                } else {
                    multiErr = 1;
                }
                goto done_multi;
            }
            if (!stableOutBuffer && !multiTruncated) {
                multiOutPos += out.pos - prevOutPos;
            }
            if (out.pos == out.size) {
                if (stableOutBuffer) {
                    multiTruncated = 1;
                    goto done_multi;
                }
                if (!multiTruncated && multiOutPos < bufSize) {
                    out = makeOutBuffer(producer, buf + multiOutPos, bufSize - multiOutPos);
                } else {
                    multiTruncated = 1;
                    out = makeOutBuffer(producer, buf, bufSize);
                }
            }
        } while (in.pos != in.size);
    }

    /* Flush any buffered output remaining after the last input byte was consumed. */
    if (!stableOutBuffer && !multiTruncated && multiRc > 0) {
        ZSTD_inBuffer emptyIn = { NULL, 0, 0 };
        while (multiRc > 0) {
            size_t const prevOutPos = out.pos;
            multiRc = ZSTD_decompressStream(dstream, &out, &emptyIn);
            if (ZSTD_isError(multiRc)) {
                ZSTD_ErrorCode const code = ZSTD_getErrorCode(multiRc);
                if (code == ZSTD_error_noForwardProgress_inputEmpty
                    || code == ZSTD_error_noForwardProgress_destFull) {
                    multiTruncated = 1;
                } else {
                    multiErr = 1;
                }
                break;
            }
            multiOutPos += out.pos - prevOutPos;
            if (out.pos == out.size) {
                if (multiOutPos < bufSize) {
                    out = makeOutBuffer(producer, buf + multiOutPos, bufSize - multiOutPos);
                } else {
                    multiTruncated = 1;
                    break;
                }
            } else if (out.pos == prevOutPos) {
                break;
            }
        }
    }

done_multi:
    /* Differential check: feeding the whole input in a single ZSTD_inBuffer
     * (which may take the single-pass shortcut) must agree with multi-chunk
     * streaming for the same parameters. */
    if (!stableOutBuffer && !multiTruncated && origSize > 0) {
        ZSTD_inBuffer in = { srcOrig, origSize, 0 };
        ZSTD_outBuffer singleOut;
        size_t singleRc = 0;
        int singleErr = 0;
        int singleTruncated = 0;

        singleBuf = (uint8_t*)FUZZ_malloc(bufSize);
        singleOut.dst = singleBuf;
        singleOut.size = bufSize;
        singleOut.pos = 0;

        configureDStream(dstream, windowLogMax, maxBlockSize, forceIgnoreChecksum, 0);

        while (in.pos < in.size) {
            size_t const prevIn = in.pos;
            size_t const prevOut = singleOut.pos;
            singleRc = ZSTD_decompressStream(dstream, &singleOut, &in);
            if (ZSTD_isError(singleRc)) {
                singleErr = 1;
                break;
            }
            if (singleOut.pos == singleOut.size && (in.pos < in.size || singleRc > 0)) {
                singleTruncated = 1;
                break;
            }
            if (in.pos == prevIn && singleOut.pos == prevOut) {
                break;
            }
        }

        if (!singleTruncated) {
            FUZZ_ASSERT(multiErr == singleErr);
            if (!multiErr) {
                FUZZ_ASSERT((multiRc == 0) == (singleRc == 0));
                if (multiRc == 0) {
                    FUZZ_ASSERT(multiOutPos == singleOut.pos);
                    FUZZ_ASSERT(FUZZ_memcmp(buf, singleBuf, multiOutPos) == 0);
                }
            }
        }
    }

#ifndef STATEFUL_FUZZING
    ZSTD_freeDStream(dstream); dstream = NULL;
#endif
    FUZZ_dataProducer_free(producer);
    free(singleBuf);
    free(buf);
    return 0;
}
