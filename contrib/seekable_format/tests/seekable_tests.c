#include <stddef.h>
#include <stdint.h>
#include <limits.h>
#include <stdlib.h>  // malloc
#include <stdio.h>
#include <assert.h>
#include <string.h>

#include "../zstd_seekable.h"
#include "zstd_errors.h"
#include "xxhash.h"


/* ZSTD_seekable_customFile implementation that reads/seeks a buffer while keeping track of total bytes read */
typedef struct {
    const void *ptr;
    size_t size;
    size_t pos;
    size_t totalRead;
} buffWrapperWithTotal_t;

static int readBuffWithTotal(void* opaque, void* buffer, size_t n)
{
    buffWrapperWithTotal_t* const buff = (buffWrapperWithTotal_t*)opaque;
    assert(buff != NULL);
    if (buff->pos + n > buff->size) return -1;
    memcpy(buffer, (const char*)buff->ptr + buff->pos, n);
    buff->pos += n;
    buff->totalRead += n;
    return 0;
}

static int seekBuffWithTotal(void* opaque, long long offset, int origin)
{
    buffWrapperWithTotal_t* const buff = (buffWrapperWithTotal_t*) opaque;
    unsigned long long newOffset;
    assert(buff != NULL);
    switch (origin) {
    case SEEK_SET:
        assert(offset >= 0);
        newOffset = (unsigned long long)offset;
        break;
    case SEEK_CUR:
        newOffset = (unsigned long long)((long long)buff->pos + offset);
        break;
    case SEEK_END:
        newOffset = (unsigned long long)((long long)buff->size + offset);
        break;
    default:
        assert(0);  /* not possible */
        return -1;
    }
    if (newOffset > buff->size) {
        return -1;
    }
    buff->pos = newOffset;
    return 0;
}

static int testFrameSizeBounds(const ZSTD_seekable* stream, const ZSTD_seekTable* table)
{
    unsigned const nbFrames = ZSTD_seekTable_getNumFrames(table);
    unsigned const indices[] = {nbFrames, nbFrames + 1, UINT_MAX};
    size_t i;
    for (i = 0; i < sizeof(indices) / sizeof(indices[0]); ++i) {
        unsigned const index = indices[i];
        size_t const results[] = {
            ZSTD_seekable_getFrameCompressedSize(stream, index),
            ZSTD_seekable_getFrameDecompressedSize(stream, index),
            ZSTD_seekTable_getFrameCompressedSize(table, index),
            ZSTD_seekTable_getFrameDecompressedSize(table, index),
        };
        size_t j;
        for (j = 0; j < sizeof(results) / sizeof(results[0]); ++j) {
            if (ZSTD_getErrorCode(results[j]) != ZSTD_error_frameIndex_tooLarge) {
                return 1;
            }
        }
    }
    return 0;
}

/* Build a valid archive whose seek table can span multiple read buffers. */
static void* createRepeatedFrameArchive(const char* data, unsigned numFrames,
                                       int checksumFlag, size_t* archiveSize)
{
    unsigned char frame[128];
    size_t const dataSize = strlen(data);
    size_t const frameSize = ZSTD_compress(frame, sizeof(frame), data, dataSize, 1);
    size_t const entrySize = checksumFlag ? 12 : 8;
    size_t capacity;
    unsigned char* archive;
    ZSTD_frameLog* frameLog;
    unsigned i;
    unsigned const checksum = (unsigned)XXH64(data, dataSize, 0);
    if (ZSTD_isError(frameSize)) return NULL;
    capacity = numFrames * (frameSize + entrySize) + 8 + ZSTD_seekTableFooterSize;
    archive = malloc(capacity);
    frameLog = ZSTD_seekable_createFrameLog(checksumFlag);
    if (archive == NULL || frameLog == NULL) goto _error;
    for (i = 0; i < numFrames; ++i) {
        size_t const status = ZSTD_seekable_logFrame(frameLog, (unsigned)frameSize,
                                                    (unsigned)dataSize, checksum);
        if (ZSTD_isError(status)) goto _error;
        memcpy(archive + i * frameSize, frame, frameSize);
    }
    {   ZSTD_outBuffer out = {archive, capacity, numFrames * frameSize};
        if (ZSTD_seekable_writeSeekTable(frameLog, &out) != 0) goto _error;
        *archiveSize = out.pos;
    }
    ZSTD_seekable_freeFrameLog(frameLog);
    return archive;
_error:
    if (frameLog != NULL) ZSTD_seekable_freeFrameLog(frameLog);
    free(archive);
    return NULL;
}

typedef struct {
    buffWrapperWithTotal_t buff;
    unsigned reads;
    unsigned seeks;
    unsigned failRead;
    unsigned failSeek;
} faultyBuff_t;

static int readFaultyBuff(void* opaque, void* buffer, size_t n)
{
    faultyBuff_t* const buff = (faultyBuff_t*)opaque;
    if (++buff->reads == buff->failRead) return -1;
    return readBuffWithTotal(&buff->buff, buffer, n);
}

static int seekFaultyBuff(void* opaque, long long offset, int origin)
{
    faultyBuff_t* const buff = (faultyBuff_t*)opaque;
    if (++buff->seeks == buff->failSeek) return -1;
    return seekBuffWithTotal(&buff->buff, offset, origin);
}

static int isUninitialized(ZSTD_seekable* stream)
{
    char output = '!';
    size_t const status = ZSTD_seekable_decompress(stream, &output, 1, 1);
    size_t const frameStatus = ZSTD_seekable_decompressFrame(stream, &output, 1, 0);
    ZSTD_seekTable* const table = ZSTD_seekTable_create_fromSeekable(stream);
    int const result = ZSTD_getErrorCode(status) == ZSTD_error_init_missing
        && ZSTD_getErrorCode(frameStatus) == ZSTD_error_init_missing
        && output == '!'
        && table == NULL
        && ZSTD_seekable_getNumFrames(stream) == 0
        && ZSTD_seekable_offsetToFrameIndex(stream, 0) == 0
        && ZSTD_seekable_offsetToFrameIndex(stream, ~0ULL) == 0
        && ZSTD_seekable_getFrameCompressedOffset(stream, 0) == ZSTD_SEEKABLE_FRAMEINDEX_TOOLARGE
        && ZSTD_seekable_getFrameDecompressedOffset(stream, 0) == ZSTD_SEEKABLE_FRAMEINDEX_TOOLARGE
        && ZSTD_getErrorCode(ZSTD_seekable_getFrameCompressedSize(stream, 0)) == ZSTD_error_frameIndex_tooLarge
        && ZSTD_getErrorCode(ZSTD_seekable_getFrameDecompressedSize(stream, 0)) == ZSTD_error_frameIndex_tooLarge;
    ZSTD_seekTable_free(table);
    return result;
}

static int testRepeatedInit(void)
{
    const char* const data[2] = {"abcdefg", "ZYXWVUT"};
    unsigned const numFrames[2] = {1, 32768};
    void* archives[2] = {NULL, NULL};
    size_t sizes[2];
    FILE* files[2] = {NULL, NULL};
    buffWrapperWithTotal_t buffers[2];
    ZSTD_seekable* const stream = ZSTD_seekable_create();
    unsigned i;
    int success = 0;
    if (stream == NULL) goto _cleanup;
    for (i = 0; i < 2; ++i) {
        archives[i] = createRepeatedFrameArchive(data[i], numFrames[i], (int)i, &sizes[i]);
        if (archives[i] == NULL) goto _cleanup;
        files[i] = tmpfile();
        if (files[i] == NULL || fwrite(archives[i], 1, sizes[i], files[i]) != sizes[i]
            || fflush(files[i]) != 0) goto _cleanup;
        buffers[i] = (buffWrapperWithTotal_t){archives[i], sizes[i], 0, 0};
    }
    /* Reuse one object across all three APIs and both checksum modes.
     * LeakSanitizer/Valgrind also checks that only one table is retained. */
    for (i = 0; i < 30; ++i) {
        unsigned const idx = i % 2;
        char output[7];
        size_t status;
        switch ((i / 2) % 3) {
        case 0:
            status = ZSTD_seekable_initBuff(stream, archives[idx], sizes[idx]);
            break;
        case 1:
            status = ZSTD_seekable_initFile(stream, files[idx]);
            break;
        default:
            {   ZSTD_seekable_customFile const src = {&buffers[idx], &readBuffWithTotal, &seekBuffWithTotal};
                status = ZSTD_seekable_initAdvanced(stream, src);
            }
            break;
        }
        if (ZSTD_isError(status) || ZSTD_seekable_getNumFrames(stream) != numFrames[idx]) goto _cleanup;
        status = ZSTD_seekable_decompressFrame(stream, output, sizeof(output), numFrames[idx] - 1);
        if (status != sizeof(output) || memcmp(output, data[idx], sizeof(output)) != 0) goto _cleanup;
        /* Leave buffered output behind for the next initialization. */
        status = ZSTD_seekable_decompress(stream, output, 1, 0);
        if (status != 1 || output[0] != data[idx][0]) goto _cleanup;
    }
    success = 1;
_cleanup:
    ZSTD_seekable_free(stream);
    for (i = 0; i < 2; ++i) {
        if (files[i] != NULL) fclose(files[i]);
        free(archives[i]);
    }
    return success;
}

static int testFailedInit(void)
{
    unsigned const numFrames = 32768;
    const unsigned char badData[ZSTD_seekTableFooterSize] = {0};
    size_t originalSize;
    size_t emptySize;
    void* const original = createRepeatedFrameArchive("abcdefg", 1, 0, &originalSize);
    void* const empty = createRepeatedFrameArchive("", 0, 0, &emptySize);
    void* archive = NULL;
    FILE* const badFile = tmpfile();
    ZSTD_seekable* const stream = ZSTD_seekable_create();
    unsigned checksumFlag;
    int success = 0;
    if (original == NULL || empty == NULL || badFile == NULL || stream == NULL) goto _cleanup;
    if (fwrite(badData, 1, sizeof(badData), badFile) != sizeof(badData)
        || fflush(badFile) != 0 || !isUninitialized(stream)) goto _cleanup;

    for (checksumFlag = 0; checksumFlag < 2; ++checksumFlag) {
        size_t archiveSize;
        unsigned failure;
        archive = createRepeatedFrameArchive("ZYXWVUT", numFrames, (int)checksumFlag, &archiveSize);
        if (archive == NULL) goto _cleanup;
        for (failure = 0; failure < 8; ++failure) {
            faultyBuff_t buff = {{archive, archiveSize, 0, 0}, 0, 0, 0, 0};
            ZSTD_seekable_customFile const src = {&buff, &readFaultyBuff, &seekFaultyBuff};
            ZSTD_ErrorCode const expected = failure < 2 ? ZSTD_error_prefix_unknown : ZSTD_error_seekableIO;
            char output[7];
            size_t status = ZSTD_seekable_initBuff(stream, original, originalSize);
            if (ZSTD_isError(status)) goto _cleanup;
            status = ZSTD_seekable_decompress(stream, output, 1, 0);
            if (status != 1 || output[0] != 'a') goto _cleanup;

            if (failure == 0) {
                status = ZSTD_seekable_initBuff(stream, badData, sizeof(badData));
            } else if (failure == 1) {
                status = ZSTD_seekable_initFile(stream, badFile);
            } else {
                /* Reads 1/2 happen before allocation; reads 3/4 after it.
                 * The loader also performs two seeks before allocation. */
                if (failure < 6) buff.failRead = failure - 1;
                else buff.failSeek = failure - 5;
                status = ZSTD_seekable_initAdvanced(stream, src);
            }
            if (ZSTD_getErrorCode(status) != expected || !isUninitialized(stream)) goto _cleanup;

            /* Consecutive failed initializations must also be harmless. */
            status = ZSTD_seekable_initBuff(stream, badData, sizeof(badData));
            if (ZSTD_getErrorCode(status) != ZSTD_error_prefix_unknown || !isUninitialized(stream)) goto _cleanup;

            /* A later successful initialization must use only the new input. */
            buff.reads = buff.seeks = buff.failRead = buff.failSeek = 0;
            status = ZSTD_seekable_initAdvanced(stream, src);
            if (ZSTD_isError(status) || ZSTD_seekable_getNumFrames(stream) != numFrames) goto _cleanup;
            status = ZSTD_seekable_decompressFrame(stream, output, sizeof(output), numFrames - 1);
            if (status != sizeof(output) || memcmp(output, "ZYXWVUT", sizeof(output)) != 0) goto _cleanup;
        }
        free(archive);
        archive = NULL;
    }

    /* A successfully initialized empty archive is not an uninitialized object. */
    if (ZSTD_isError(ZSTD_seekable_initBuff(stream, empty, emptySize))) goto _cleanup;
    {   char output;
        if (ZSTD_seekable_getNumFrames(stream) != 0
            || ZSTD_seekable_offsetToFrameIndex(stream, 0) != 0
            || ZSTD_seekable_decompress(stream, &output, 1, 0) != 0
            || ZSTD_getErrorCode(ZSTD_seekable_decompressFrame(stream, &output, 1, 0)) != ZSTD_error_frameIndex_tooLarge)
            goto _cleanup;
    }
    success = 1;
_cleanup:
    ZSTD_seekable_free(stream);
    if (badFile != NULL) fclose(badFile);
    free(archive);
    free(empty);
    free(original);
    return success;
}

/* Source that can fail a single read or seek on demand. calls is bounded so
 * that a regression fails instead of hanging; it is reset for each request. */
enum { LIMITED_SOURCE_MAX_CALLS = 128 };
typedef enum { limitedFaultNone, limitedFaultRead, limitedFaultSeek } limitedFault_t;
typedef struct {
    buffWrapperWithTotal_t buff;
    unsigned calls;
    limitedFault_t fault;
} limitedSource_t;

static int readLimitedSource(void* opaque, void* buffer, size_t n)
{
    limitedSource_t* const src = (limitedSource_t*)opaque;
    int result;
    if (++src->calls > LIMITED_SOURCE_MAX_CALLS) return -1;
    result = readBuffWithTotal(&src->buff, buffer, n);
    /* A failed real read may still have consumed source bytes. */
    if (result >= 0 && src->fault == limitedFaultRead) {
        src->fault = limitedFaultNone;
        return -1;
    }
    return result;
}

static int seekLimitedSource(void* opaque, long long offset, int origin)
{
    limitedSource_t* const src = (limitedSource_t*)opaque;
    if (++src->calls > LIMITED_SOURCE_MAX_CALLS) return -1;
    if (src->fault == limitedFaultSeek) {
        src->fault = limitedFaultNone;
        return -1;
    }
    return seekBuffWithTotal(&src->buff, offset, origin);
}

static size_t decompressFrameWithBudget(ZSTD_seekable* stream, limitedSource_t* src,
                                        void* dst, size_t len, unsigned frame)
{
    src->calls = 0;
    return ZSTD_seekable_decompressFrame(stream, dst, len, frame);
}

/* A failed request must discard the cached frame, so that the next request
 * seeks and restarts instead of resuming from stale decoder or source state.
 * Frame 0 is "ABCDEFGHIJ" (declared as declaredSize bytes), frame 1 is "xyz". */
static int testRecoveryAfterErrors(unsigned declaredSize, int expectIOErrors)
{
    char const data[] = "ABCDEFGHIJ";
    char const tail[] = "xyz";
    size_t const dataSize = sizeof(data) - 1;
    size_t const tailSize = sizeof(tail) - 1;
    unsigned char archive[512];
    char out[64];
    size_t cSize;
    size_t tailCSize;
    size_t status = 0;
    char const* operation = "construct archive";
    ZSTD_frameLog* log = ZSTD_seekable_createFrameLog(1);
    ZSTD_seekable* const stream = ZSTD_seekable_create();
    ZSTD_outBuffer seekTable = {archive, sizeof(archive), 0};
    limitedSource_t src = {{archive, 0, 0, 0}, 0, limitedFaultNone};
    int failed = 1;
    if (log == NULL || stream == NULL) goto cleanup;

    cSize = ZSTD_compress(archive, sizeof(archive), data, dataSize, 1);
    if (ZSTD_isError(cSize)) { status = cSize; goto cleanup; }
    status = ZSTD_seekable_logFrame(log, (unsigned)cSize, declaredSize,
                                   (unsigned)XXH64(data, dataSize, 0));
    if (ZSTD_isError(status)) goto cleanup;
    tailCSize = ZSTD_compress(archive + cSize, sizeof(archive) - cSize,
                             tail, tailSize, 1);
    if (ZSTD_isError(tailCSize)) { status = tailCSize; goto cleanup; }
    status = ZSTD_seekable_logFrame(log, (unsigned)tailCSize, (unsigned)tailSize,
                                   (unsigned)XXH64(tail, tailSize, 0));
    if (ZSTD_isError(status)) goto cleanup;
    seekTable.pos = cSize + tailCSize;
    status = ZSTD_seekable_writeSeekTable(log, &seekTable);
    if (status != 0) goto cleanup;

    src.buff.size = seekTable.pos;
    operation = "initialize source";
    {   ZSTD_seekable_customFile const custom = {&src, readLimitedSource, seekLimitedSource};
        status = ZSTD_seekable_initAdvanced(stream, custom);
    }
    if (ZSTD_isError(status)) goto cleanup;

    if (!expectIOErrors) {
        /* The completed frame is shorter than declared. */
        operation = "reject frame-size mismatch";
        status = decompressFrameWithBudget(stream, &src, out, sizeof(out), 0);
        if (ZSTD_getErrorCode(status) != ZSTD_error_corruption_detected) goto cleanup;
        operation = "read tail after corruption";
        status = decompressFrameWithBudget(stream, &src, out, sizeof(out), 1);
        if (status != tailSize || memcmp(out, tail, tailSize) != 0) goto cleanup;
        operation = "reject mismatch after recovery";
        status = decompressFrameWithBudget(stream, &src, out, sizeof(out), 0);
        if (ZSTD_getErrorCode(status) != ZSTD_error_corruption_detected) goto cleanup;
    } else {
        limitedFault_t fault;
        for (fault = limitedFaultRead; fault <= limitedFaultSeek; ++fault) {
            /* Select the later frame first, so the failed request must
             * seek backwards and restart rather than reuse its state. */
            operation = "prepare I/O retry";
            status = decompressFrameWithBudget(stream, &src, out, sizeof(out), 1);
            if (status != tailSize || memcmp(out, tail, tailSize) != 0) goto cleanup;
            src.fault = fault;
            operation = fault == limitedFaultRead ? "inject read failure" : "inject seek failure";
            status = decompressFrameWithBudget(stream, &src, out, sizeof(out), 0);
            if (ZSTD_getErrorCode(status) != ZSTD_error_seekableIO) goto cleanup;
            operation = fault == limitedFaultRead ? "retry failed read" : "retry failed seek";
            status = decompressFrameWithBudget(stream, &src, out, sizeof(out), 0);
            if (status != dataSize || memcmp(out, data, dataSize) != 0) goto cleanup;
        }
    }
    failed = 0;

cleanup:
    if (failed) {
        fprintf(stderr, "error recovery (declared %u, I/O faults %d), %s: %s (%zu)\n",
                declaredSize, expectIOErrors, operation, ZSTD_getErrorName(status), status);
    }
    ZSTD_seekable_freeFrameLog(log);
    ZSTD_seekable_free(stream);
    return failed;
}

static int testSeekTableValidation(void)
{
    ZSTD_seekable* const stream = ZSTD_seekable_create();
    size_t validSize;
    void* const validArchive = createRepeatedFrameArchive("abcdefg", 1, 1, &validSize);
    int success = 0;
    if (stream == NULL || validArchive == NULL) goto _cleanup;

    /* Reject numFrames values that would overflow U32 tableSize math
     * (with and without checksumFlag) before computing table offsets. */
    {   uint8_t const badFooters[4][17] = {
            { 0x5e, 0x2a, 0x4d, 0x18, 0x09, 0x00, 0x00, 0x00,
              0x00, 0x00, 0x00, 0x40, 0x00, 0xb1, 0xea, 0x92, 0x8f },
            { 0x5e, 0x2a, 0x4d, 0x18, 0x09, 0x00, 0x00, 0x00,
              0xff, 0xff, 0xff, 0xff, 0x00, 0xb1, 0xea, 0x92, 0x8f },
            { 0x5e, 0x2a, 0x4d, 0x18, 0x09, 0x00, 0x00, 0x00,
              0x00, 0x00, 0x00, 0x40, 0x80, 0xb1, 0xea, 0x92, 0x8f },
            { 0x5e, 0x2a, 0x4d, 0x18, 0x09, 0x00, 0x00, 0x00,
              0xff, 0xff, 0xff, 0xff, 0x80, 0xb1, 0xea, 0x92, 0x8f },
        };
        size_t i;
        for (i = 0; i < sizeof(badFooters) / sizeof(badFooters[0]); ++i) {
            size_t const st = ZSTD_seekable_initBuff(stream, badFooters[i], sizeof(badFooters[i]));
            if (ZSTD_getErrorCode(st) != ZSTD_error_corruption_detected
                || !isUninitialized(stream)) goto _cleanup;
        }
    }

    /* Reject skippable payload sizes that would wrap U32 when adding header size. */
    {   uint8_t const badPayloadHeaders[2][17] = {
            { 0x5e, 0x2a, 0x4d, 0x18, 0xf8, 0xff, 0xff, 0xff,
              0x00, 0x00, 0x00, 0x00, 0x00, 0xb1, 0xea, 0x92, 0x8f },
            { 0x5e, 0x2a, 0x4d, 0x18, 0xff, 0xff, 0xff, 0xff,
              0x00, 0x00, 0x00, 0x00, 0x00, 0xb1, 0xea, 0x92, 0x8f },
        };
        size_t i;
        for (i = 0; i < sizeof(badPayloadHeaders) / sizeof(badPayloadHeaders[0]); ++i) {
            size_t const st = ZSTD_seekable_initBuff(stream, badPayloadHeaders[i], sizeof(badPayloadHeaders[i]));
            if (ZSTD_getErrorCode(st) != ZSTD_error_prefix_unknown
                || !isUninitialized(stream)) goto _cleanup;
        }
    }

    /* Reject truncated inputs whose footer or seek table extends before byte 0. */
    {   uint8_t const shortBuf[4] = { 0, 0, 0, 0 };
        uint8_t const oversizedTable[17] = {
            0x5e, 0x2a, 0x4d, 0x18, 0x29, 0x00, 0x00, 0x00,
            0x04, 0x00, 0x00, 0x00, 0x00, 0xb1, 0xea, 0x92, 0x8f,
        };
        if (ZSTD_getErrorCode(ZSTD_seekable_initBuff(stream, shortBuf, sizeof(shortBuf))) != ZSTD_error_seekableIO
            || !isUninitialized(stream)) goto _cleanup;
        if (ZSTD_getErrorCode(ZSTD_seekable_initBuff(stream, oversizedTable, sizeof(oversizedTable))) != ZSTD_error_seekableIO
            || !isUninitialized(stream)) goto _cleanup;
    }

    /* Reject NULL sources and callbacks, discarding any previously loaded table. */
    {   buffWrapperWithTotal_t validBuff = {validArchive, validSize, 0, 0};
        ZSTD_seekable_customFile const nullRead = {&validBuff, NULL, &seekBuffWithTotal};
        ZSTD_seekable_customFile const nullSeek = {&validBuff, &readBuffWithTotal, NULL};
        ZSTD_seekable_customFile const nullBoth = {NULL, NULL, NULL};
        unsigned step;
        for (step = 0; step < 6; ++step) {
            size_t st;
            if (ZSTD_isError(ZSTD_seekable_initBuff(stream, validArchive, validSize))) goto _cleanup;
            switch (step) {
            case 0: st = ZSTD_seekable_initBuff(stream, NULL, 0); break;
            case 1: st = ZSTD_seekable_initBuff(stream, NULL, 16); break;
            case 2: st = ZSTD_seekable_initFile(stream, NULL); break;
            case 3: st = ZSTD_seekable_initAdvanced(stream, nullRead); break;
            case 4: st = ZSTD_seekable_initAdvanced(stream, nullSeek); break;
            default: st = ZSTD_seekable_initAdvanced(stream, nullBoth); break;
            }
            if (ZSTD_getErrorCode(st) != ZSTD_error_seekableIO
                || !isUninitialized(stream)) goto _cleanup;
        }
    }

    /* Zero-length decompression on a checksummed archive must not touch dst. */
    if (ZSTD_isError(ZSTD_seekable_initBuff(stream, validArchive, validSize))) goto _cleanup;
    if (ZSTD_seekable_decompress(stream, NULL, 0, 0) != 0) goto _cleanup;
    if (ZSTD_seekable_decompress(stream, NULL, 0, 3) != 0) goto _cleanup;

    success = 1;
_cleanup:
    free(validArchive);
    ZSTD_seekable_free(stream);
    return success;
}

static int testChecksumFlagAndSeekTableWrites(void)
{
    int const truthyFlags[3] = {2, -1, -2};
    char const payload[] = "seekable checksum test";
    size_t const payloadSize = sizeof(payload) - 1;
    ZSTD_seekable* const stream = ZSTD_seekable_create();
    ZSTD_seekable_CStream* const zcs = ZSTD_seekable_createCStream();
    size_t fi;
    int success = 0;
    if (stream == NULL || zcs == NULL) goto _cleanup;

    for (fi = 0; fi < sizeof(truthyFlags) / sizeof(truthyFlags[0]); ++fi) {
        int const flag = truthyFlags[fi];
        unsigned char archive[256];
        char out[64];

        /* Raw frameLog API: normalize checksumFlag, allow zero-sized query,
         * and finish the remaining table in one call after a 1-byte write. */
        {   size_t const cSize = ZSTD_compress(archive, sizeof(archive), payload, payloadSize, 1);
            ZSTD_frameLog* const fl = ZSTD_seekable_createFrameLog(flag);
            size_t const expectedTableSize = 8 + 12 + ZSTD_seekTableFooterSize;
            ZSTD_outBuffer nullOut = {NULL, 0, 0};
            ZSTD_outBuffer tinyOut = {archive, cSize + 1, cSize};
            ZSTD_outBuffer restOut;
            size_t rem;
            if (ZSTD_isError(cSize) || fl == NULL) {
                ZSTD_seekable_freeFrameLog(fl);
                goto _cleanup;
            }
            if (ZSTD_isError(ZSTD_seekable_logFrame(fl, (unsigned)cSize, (unsigned)payloadSize,
                                                    (unsigned)XXH64(payload, payloadSize, 0)))) {
                ZSTD_seekable_freeFrameLog(fl);
                goto _cleanup;
            }
            if (ZSTD_seekable_writeSeekTable(fl, &nullOut) != expectedTableSize) {
                ZSTD_seekable_freeFrameLog(fl);
                goto _cleanup;
            }
            rem = ZSTD_seekable_writeSeekTable(fl, &tinyOut);
            if (rem != expectedTableSize - 1 || tinyOut.pos != cSize + 1) {
                ZSTD_seekable_freeFrameLog(fl);
                goto _cleanup;
            }
            restOut = (ZSTD_outBuffer){archive, cSize + expectedTableSize, tinyOut.pos};
            rem = ZSTD_seekable_writeSeekTable(fl, &restOut);
            ZSTD_seekable_freeFrameLog(fl);
            if (rem != 0 || restOut.pos != cSize + expectedTableSize) goto _cleanup;
            if (archive[restOut.pos - 5] != 0x80) goto _cleanup;

            if (ZSTD_isError(ZSTD_seekable_initBuff(stream, archive, restOut.pos))) goto _cleanup;
            if (ZSTD_seekable_decompress(stream, out, sizeof(out), 0) != payloadSize
                || memcmp(out, payload, payloadSize) != 0) goto _cleanup;

            /* Corrupting the stored checksum must fail decompression. */
            archive[restOut.pos - ZSTD_seekTableFooterSize - 4] ^= 0x01;
            if (ZSTD_isError(ZSTD_seekable_initBuff(stream, archive, restOut.pos))) goto _cleanup;
            if (ZSTD_getErrorCode(ZSTD_seekable_decompress(stream, out, sizeof(out), 0))
                != ZSTD_error_corruption_detected) goto _cleanup;
        }

        /* Streaming compressor API: normalize checksumFlag in initCStream too. */
        {   ZSTD_inBuffer inb = {payload, payloadSize, 0};
            ZSTD_outBuffer outb = {archive, sizeof(archive), 0};
            if (ZSTD_isError(ZSTD_seekable_initCStream(zcs, 1, flag, 128))) goto _cleanup;
            if (ZSTD_isError(ZSTD_seekable_compressStream(zcs, &outb, &inb))
                || inb.pos != inb.size) goto _cleanup;
            if (ZSTD_seekable_endStream(zcs, &outb) != 0) goto _cleanup;
            if (outb.pos < ZSTD_seekTableFooterSize + 12) goto _cleanup;
            if (archive[outb.pos - 5] != 0x80) goto _cleanup;

            if (ZSTD_isError(ZSTD_seekable_initBuff(stream, archive, outb.pos))) goto _cleanup;
            if (ZSTD_seekable_decompress(stream, out, sizeof(out), 0) != payloadSize
                || memcmp(out, payload, payloadSize) != 0) goto _cleanup;

            archive[outb.pos - ZSTD_seekTableFooterSize - 4] ^= 0x01;
            if (ZSTD_isError(ZSTD_seekable_initBuff(stream, archive, outb.pos))) goto _cleanup;
            if (ZSTD_getErrorCode(ZSTD_seekable_decompress(stream, out, sizeof(out), 0))
                != ZSTD_error_corruption_detected) goto _cleanup;
        }
    }

    /* Incremental 1/2/3-byte seek-table writes across all word and footer boundaries. */
    {   int const modes[2] = {0, 2};
        size_t mi;
        for (mi = 0; mi < 2; ++mi) {
            unsigned char archive[256];
            char out[64];
            size_t const cSize = ZSTD_compress(archive, sizeof(archive), payload, payloadSize, 1);
            ZSTD_frameLog* const fl = ZSTD_seekable_createFrameLog(modes[mi]);
            size_t cursor;
            size_t iter = 0;
            if (ZSTD_isError(cSize) || fl == NULL) {
                ZSTD_seekable_freeFrameLog(fl);
                goto _cleanup;
            }
            if (ZSTD_isError(ZSTD_seekable_logFrame(fl, (unsigned)cSize, (unsigned)payloadSize,
                                                    (unsigned)XXH64(payload, payloadSize, 0)))) {
                ZSTD_seekable_freeFrameLog(fl);
                goto _cleanup;
            }
            cursor = cSize;
            for (;;) {
                size_t const step = (iter++ % 3) + 1;
                size_t const limit = (cursor + step < sizeof(archive)) ? (cursor + step) : sizeof(archive);
                ZSTD_outBuffer outb = {archive, limit, cursor};
                size_t const rem = ZSTD_seekable_writeSeekTable(fl, &outb);
                if (ZSTD_isError(rem) || (rem != 0 && outb.pos <= cursor)) {
                    ZSTD_seekable_freeFrameLog(fl);
                    goto _cleanup;
                }
                cursor = outb.pos;
                if (rem == 0) break;
            }
            ZSTD_seekable_freeFrameLog(fl);

            if (ZSTD_isError(ZSTD_seekable_initBuff(stream, archive, cursor))) goto _cleanup;
            if (ZSTD_seekable_decompress(stream, out, sizeof(out), 0) != payloadSize
                || memcmp(out, payload, payloadSize) != 0) goto _cleanup;
        }
    }

    success = 1;
_cleanup:
    ZSTD_seekable_freeCStream(zcs);
    ZSTD_seekable_free(stream);
    return success;
}

static int testCompressorBufferBounds(void)
{
    unsigned char buf[64];
    ZSTD_inBuffer badIn = {buf, 10, 11};
    ZSTD_inBuffer okIn = {buf, 10, 0};
    ZSTD_inBuffer emptyIn = {buf, 0, 0};
    ZSTD_inBuffer nullEmptyIn = {NULL, 0, 0};
    ZSTD_outBuffer badOut = {buf, 10, 11};
    ZSTD_outBuffer okOut = {buf, sizeof(buf), 0};
    ZSTD_seekable_CStream* const zcs = ZSTD_seekable_createCStream();
    ZSTD_frameLog* const fl = ZSTD_seekable_createFrameLog(0);
    int success = 0;
    memset(buf, 'x', sizeof(buf));
    if (zcs == NULL || fl == NULL) goto _cleanup;
    if (ZSTD_isError(ZSTD_seekable_initCStream(zcs, 1, 0, 128))) goto _cleanup;
    if (ZSTD_isError(ZSTD_seekable_logFrame(fl, 10, 10, 0))) goto _cleanup;

    if (ZSTD_getErrorCode(ZSTD_seekable_compressStream(zcs, &okOut, &badIn)) != ZSTD_error_srcSize_wrong) goto _cleanup;
    if (ZSTD_getErrorCode(ZSTD_seekable_compressStream(zcs, &badOut, &okIn)) != ZSTD_error_dstSize_tooSmall) goto _cleanup;
    if (ZSTD_getErrorCode(ZSTD_seekable_compressStream(zcs, &badOut, &emptyIn)) != ZSTD_error_dstSize_tooSmall) goto _cleanup;
    if (ZSTD_isError(ZSTD_seekable_compressStream(zcs, &okOut, &nullEmptyIn))) goto _cleanup;
    if (ZSTD_getErrorCode(ZSTD_seekable_endFrame(zcs, &badOut)) != ZSTD_error_dstSize_tooSmall) goto _cleanup;
    if (ZSTD_getErrorCode(ZSTD_seekable_endStream(zcs, &badOut)) != ZSTD_error_dstSize_tooSmall) goto _cleanup;
    if (ZSTD_getErrorCode(ZSTD_seekable_writeSeekTable(fl, &badOut)) != ZSTD_error_dstSize_tooSmall) goto _cleanup;

    /* Reject pos > size even after partially writing up to the descriptor byte. */
    {   ZSTD_outBuffer partialOut = {buf, 20, 0};
        size_t const rem = ZSTD_seekable_writeSeekTable(fl, &partialOut);
        if (rem != 5 || partialOut.pos != 20) goto _cleanup;
        if (ZSTD_getErrorCode(ZSTD_seekable_writeSeekTable(fl, &badOut)) != ZSTD_error_dstSize_tooSmall) goto _cleanup;
    }

    success = 1;
_cleanup:
    ZSTD_seekable_freeFrameLog(fl);
    ZSTD_seekable_freeCStream(zcs);
    return success;
}

/* Basic unit tests for zstd seekable format */
int main(int argc, const char** argv)
{
    unsigned testNb = 1;
    (void)argc; (void)argv;
    printf("Beginning zstd seekable format tests...\n");

    printf("Test %u - simple round trip: ", testNb++);
    {   size_t const inSize = 4000;
        void* const inBuffer = malloc(inSize);
        assert(inBuffer != NULL);

        size_t const seekCapacity = 5000;
        void* const seekBuffer = malloc(seekCapacity);
        assert(seekBuffer != NULL);
        size_t seekSize;

        size_t const outCapacity = inSize;
        void* const outBuffer = malloc(outCapacity);
        assert(outBuffer != NULL);

        ZSTD_seekable_CStream* const zscs = ZSTD_seekable_createCStream();
        assert(zscs != NULL);

        { size_t const initStatus = ZSTD_seekable_initCStream(zscs, 9, 0 /* checksumFlag */, (unsigned)inSize /* maxFrameSize */);
          assert(!ZSTD_isError(initStatus));
        }

        {   ZSTD_outBuffer outb = { .dst=seekBuffer, .pos=0, .size=seekCapacity };
            ZSTD_inBuffer inb = { .src=inBuffer, .pos=0, .size=inSize };

            size_t const cStatus = ZSTD_seekable_compressStream(zscs, &outb, &inb);
            assert(!ZSTD_isError(cStatus));
            assert(inb.pos == inb.size);

            size_t const endStatus = ZSTD_seekable_endStream(zscs, &outb);
            assert(!ZSTD_isError(endStatus));
            seekSize = outb.pos;
        }

        ZSTD_seekable* const stream = ZSTD_seekable_create();
        assert(stream != NULL);
        { size_t const initStatus = ZSTD_seekable_initBuff(stream, seekBuffer, seekSize);
          assert(!ZSTD_isError(initStatus)); }

        { size_t const decStatus = ZSTD_seekable_decompress(stream, outBuffer, outCapacity, 0);
          assert(decStatus == inSize); }

        /* unit test ZSTD_seekTable functions */
        ZSTD_seekTable* const zst = ZSTD_seekTable_create_fromSeekable(stream);
        assert(zst != NULL);

        unsigned const nbFrames = ZSTD_seekTable_getNumFrames(zst);
        assert(nbFrames > 0);

        unsigned long long const frame0Offset = ZSTD_seekTable_getFrameCompressedOffset(zst, 0);
        assert(frame0Offset == 0);

        unsigned long long const content0Offset = ZSTD_seekTable_getFrameDecompressedOffset(zst, 0);
        assert(content0Offset == 0);

        size_t const cSize = ZSTD_seekTable_getFrameCompressedSize(zst, 0);
        assert(!ZSTD_isError(cSize));
        assert(cSize <= seekCapacity);

        size_t const origSize = ZSTD_seekTable_getFrameDecompressedSize(zst, 0);
        assert(origSize == inSize);

        /* out-of-range frame index must be rejected, not read past the table */
        assert(ZSTD_isError(ZSTD_seekTable_getFrameCompressedSize(zst, nbFrames)));
        assert(ZSTD_isError(ZSTD_seekTable_getFrameDecompressedSize(zst, nbFrames)));

        unsigned const fo1idx = ZSTD_seekTable_offsetToFrameIndex(zst, 1);
        assert(fo1idx == 0);

        int const boundsStatus = testFrameSizeBounds(stream, zst);
        free(inBuffer);
        free(seekBuffer);
        free(outBuffer);
        ZSTD_seekable_freeCStream(zscs);
        ZSTD_seekTable_free(zst);
        ZSTD_seekable_free(stream);
        if (boundsStatus != 0) goto _test_error;
    }
    printf("Success!\n");


    printf("Test %u - check that seekable decompress does not hang: ", testNb++);
    {   /* Github issue #2335 */
        const size_t compressed_size = 17;
        const uint8_t compressed_data[17] = {
            '^',
            '*',
            'M',
            '\x18',
            '\t',
            '\x00',
            '\x00',
            '\x00',
            '\x00',
            '\x00',
            '\x00',
            '\x00',
            (uint8_t)('\x03'),
            (uint8_t)('\xb1'),
            (uint8_t)('\xea'),
            (uint8_t)('\x92'),
            (uint8_t)('\x8f'),
        };
        const size_t uncompressed_size = 32;
        uint8_t uncompressed_data[32];

        ZSTD_seekable* const stream = ZSTD_seekable_create();
        assert(stream != NULL);
        {   size_t const status = ZSTD_seekable_initBuff(stream, compressed_data, compressed_size);
            if (ZSTD_isError(status)) {
                ZSTD_seekable_free(stream);
                goto _test_error;
        }   }

        /* This valid seek table has no frames, so even index 0 is invalid. */
        {   ZSTD_seekTable* const table = ZSTD_seekTable_create_fromSeekable(stream);
            assert(table != NULL);
            assert(ZSTD_seekTable_getNumFrames(table) == 0);
            int const boundsStatus = testFrameSizeBounds(stream, table);
            ZSTD_seekTable_free(table);
            if (boundsStatus != 0) {
                ZSTD_seekable_free(stream);
                goto _test_error;
        }   }

        /* Should return an error, but not hang */
        {   const size_t offset = 2;
            size_t const status = ZSTD_seekable_decompress(stream, uncompressed_data, uncompressed_size, offset);
            if (!ZSTD_isError(status)) {
                ZSTD_seekable_free(stream);
                goto _test_error;
        }   }

        ZSTD_seekable_free(stream);
    }
    printf("Success!\n");

    printf("Test %u - check #2 that seekable decompress does not hang: ", testNb++);
    {   /* Github issue #FIXME */
        const size_t compressed_size = 27;
        const uint8_t compressed_data[27] = {
            (uint8_t)'\x28',
            (uint8_t)'\xb5',
            (uint8_t)'\x2f',
            (uint8_t)'\xfd',
            (uint8_t)'\x00',
            (uint8_t)'\x32',
            (uint8_t)'\x91',
            (uint8_t)'\x00',
            (uint8_t)'\x00',
            (uint8_t)'\x00',
            (uint8_t)'\x5e',
            (uint8_t)'\x2a',
            (uint8_t)'\x4d',
            (uint8_t)'\x18',
            (uint8_t)'\x09',
            (uint8_t)'\x00',
            (uint8_t)'\x00',
            (uint8_t)'\x00',
            (uint8_t)'\x00',
            (uint8_t)'\x00',
            (uint8_t)'\x00',
            (uint8_t)'\x00',
            (uint8_t)'\x00',
            (uint8_t)'\xb1',
            (uint8_t)'\xea',
            (uint8_t)'\x92',
            (uint8_t)'\x8f',
        };
        const size_t uncompressed_size = 400;
        uint8_t uncompressed_data[400];

        ZSTD_seekable* stream = ZSTD_seekable_create();
        size_t status = ZSTD_seekable_initBuff(stream, compressed_data, compressed_size);
        if (ZSTD_isError(status)) {
            ZSTD_seekable_free(stream);
            goto _test_error;
        }

        const size_t offset = 2;
        /* Should return an error, but not hang */
        status = ZSTD_seekable_decompress(stream, uncompressed_data, uncompressed_size, offset);
        if (!ZSTD_isError(status)) {
            ZSTD_seekable_free(stream);
            goto _test_error;
        }

        ZSTD_seekable_free(stream);
    }
    printf("Success!\n");


    printf("Test %u - check ZSTD magic in compressing empty string: ", testNb++);
    { // compressing empty string should return a zstd header
        size_t const capacity = 255;
        char* inBuffer = malloc(capacity);
        assert(inBuffer != NULL);
        inBuffer[0] = '\0';
        void* const outBuffer = malloc(capacity);
        assert(outBuffer != NULL);

        ZSTD_seekable_CStream *s = ZSTD_seekable_createCStream();
        ZSTD_seekable_initCStream(s, 1, 1, 255);

        ZSTD_inBuffer input = { .src=inBuffer, .pos=0, .size=0 };
        ZSTD_outBuffer output = { .dst=outBuffer, .pos=0, .size=capacity };

        ZSTD_seekable_compressStream(s, &output, &input);
        ZSTD_seekable_endStream(s, &output);

        if((((char*)output.dst)[0] != '\x28') | (((char*)output.dst)[1] != '\xb5') | (((char*)output.dst)[2] != '\x2f') | (((char*)output.dst)[3] != '\xfd')) {
            printf("%#02x %#02x %#02x %#02x\n", ((char*)output.dst)[0], ((char*)output.dst)[1] , ((char*)output.dst)[2] , ((char*)output.dst)[3] );

            free(inBuffer);
            free(outBuffer);
            ZSTD_seekable_freeCStream(s);
            goto _test_error;
        }

        free(inBuffer);
        free(outBuffer);
        ZSTD_seekable_freeCStream(s);
    }
    printf("Success!\n");


    printf("Test %u - multiple decompress calls: ", testNb++);
    {   char const inBuffer[] = "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt";
        size_t const inSize = sizeof(inBuffer);

        size_t const seekCapacity = 5000;
        void* const seekBuffer = malloc(seekCapacity);
        assert(seekBuffer != NULL);
        size_t seekSize;

        size_t const outCapacity = inSize;
        char* const outBuffer = malloc(outCapacity);
        assert(outBuffer != NULL);

        ZSTD_seekable_CStream* const zscs = ZSTD_seekable_createCStream();
        assert(zscs != NULL);

        /* compress test data with a small frame size to ensure multiple frames in the output */
        unsigned const maxFrameSize = 40;
        { size_t const initStatus = ZSTD_seekable_initCStream(zscs, 9, 0 /* checksumFlag */, maxFrameSize);
          assert(!ZSTD_isError(initStatus));
        }

        {   ZSTD_outBuffer outb = { .dst=seekBuffer, .pos=0, .size=seekCapacity };
            ZSTD_inBuffer inb = { .src=inBuffer, .pos=0, .size=inSize };

            while (inb.pos < inb.size) {
                size_t const cStatus = ZSTD_seekable_compressStream(zscs, &outb, &inb);
                assert(!ZSTD_isError(cStatus));
            }

            size_t const endStatus = ZSTD_seekable_endStream(zscs, &outb);
            assert(!ZSTD_isError(endStatus));
            seekSize = outb.pos;
        }

        ZSTD_seekable* const stream = ZSTD_seekable_create();
        assert(stream != NULL);
        buffWrapperWithTotal_t buffWrapper = {seekBuffer, seekSize, 0, 0};
        { ZSTD_seekable_customFile srcFile = {&buffWrapper, &readBuffWithTotal, &seekBuffWithTotal};
          size_t const initStatus = ZSTD_seekable_initAdvanced(stream, srcFile);
          assert(!ZSTD_isError(initStatus)); }

        /* Perform a series of small reads and seeks (repeatedly read 1 byte and skip 1 byte)
           and check that we didn't reread input data unnecessarily */
        size_t pos;
        for (pos = 0; pos < inSize; pos += 2) {
            size_t const decStatus = ZSTD_seekable_decompress(stream, outBuffer, 1, pos);
            if (decStatus != 1 || outBuffer[0] != inBuffer[pos]) {
                free(seekBuffer);
                free(outBuffer);
                ZSTD_seekable_freeCStream(zscs);
                ZSTD_seekable_free(stream);
                goto _test_error;
            }
        }
        if (buffWrapper.totalRead > seekSize) {
            /* We read more than the compressed size, meaning there were some rereads.
               This is unneeded because we only seeked forward. */
            printf("Too much data read: %zu read, with compressed size %zu\n", buffWrapper.totalRead, seekSize);
            free(seekBuffer);
            free(outBuffer);
            ZSTD_seekable_freeCStream(zscs);
            ZSTD_seekable_free(stream);
            goto _test_error;
        }

        /* Perform some reads and seeks to ensure correctness */
        struct {
            size_t offset;
            size_t size;
        } const tests[] = {  /* Assume the frame size is 40 */
            {20, 40}, /* read partial data from two frames */
            {60, 10}, /* continue reading from the same offset */
            {50, 20}, /* seek backward within the same frame */
            {10, 10}, /* seek backward to a different frame */
            {25, 10}, /* seek forward within the same frame */
            {60, 10}, /* seek forward to a different frame */
        };
        size_t idx;
        for (idx = 0; idx < sizeof(tests) / sizeof(tests[0]); idx++) {
            size_t const decStatus = ZSTD_seekable_decompress(stream, outBuffer, tests[idx].size, tests[idx].offset);
            if (decStatus != tests[idx].size || memcmp(outBuffer, inBuffer + tests[idx].offset, tests[idx].size) != 0) {
                free(seekBuffer);
                free(outBuffer);
                ZSTD_seekable_freeCStream(zscs);
                ZSTD_seekable_free(stream);
                goto _test_error;
            }
        }

        free(seekBuffer);
        free(outBuffer);
        ZSTD_seekable_freeCStream(zscs);
        ZSTD_seekable_free(stream);
    }
    printf("Success!\n");

    printf("Test %u - reject seek table with numFrames beyond format max: ", testNb++);
    {   /* A corrupt footer claiming numFrames > ZSTD_SEEKABLE_MAXFRAMES must be
         * rejected up front: such a value overflows the seek table size math. */
        const uint8_t compressed_data[17] = {
            0x5e, 0x2a, 0x4d, 0x18,       /* skippable frame magic (| 0xE) */
            0x09, 0x00, 0x00, 0x00,       /* skippable frame size = 9 */
            0x01, 0x00, 0x00, 0x08,       /* footer: numFrames = 0x08000001 */
            0x00,                         /* footer: seek table descriptor */
            0xb1, 0xea, 0x92, 0x8f,       /* seekable magic number */
        };

        ZSTD_seekable* const stream = ZSTD_seekable_create();
        assert(stream != NULL);
        {   size_t const status = ZSTD_seekable_initBuff(stream, compressed_data, sizeof(compressed_data));
            if (ZSTD_getErrorCode(status) != ZSTD_error_corruption_detected) {
                ZSTD_seekable_free(stream);
                goto _test_error;
        }   }
        ZSTD_seekable_free(stream);
    }
    printf("Success!\n");

    printf("Test %u - decompress at and past the end of the data: ", testNb++);
    {   char const inBuffer[] = "Lorem ipsum dolor sit amet";
        size_t const inSize = sizeof(inBuffer);

        size_t const seekCapacity = 5000;
        void* const seekBuffer = malloc(seekCapacity);
        assert(seekBuffer != NULL);
        size_t seekSize;

        char outBuffer[16];

        ZSTD_seekable_CStream* const zscs = ZSTD_seekable_createCStream();
        assert(zscs != NULL);
        { size_t const initStatus = ZSTD_seekable_initCStream(zscs, 9, 0 /* checksumFlag */, 0 /* maxFrameSize */);
          assert(!ZSTD_isError(initStatus));
        }

        {   ZSTD_outBuffer outb = { .dst=seekBuffer, .pos=0, .size=seekCapacity };
            ZSTD_inBuffer inb = { .src=inBuffer, .pos=0, .size=inSize };

            size_t const cStatus = ZSTD_seekable_compressStream(zscs, &outb, &inb);
            assert(!ZSTD_isError(cStatus));
            assert(inb.pos == inb.size);

            size_t const endStatus = ZSTD_seekable_endStream(zscs, &outb);
            assert(!ZSTD_isError(endStatus));
            seekSize = outb.pos;
        }

        ZSTD_seekable* const stream = ZSTD_seekable_create();
        assert(stream != NULL);
        { size_t const initStatus = ZSTD_seekable_initBuff(stream, seekBuffer, seekSize);
          assert(!ZSTD_isError(initStatus)); }

        {   size_t const atEnd = ZSTD_seekable_decompress(stream, outBuffer, sizeof(outBuffer), inSize);
            size_t const pastEnd = ZSTD_seekable_decompress(stream, outBuffer, sizeof(outBuffer), inSize + 5000);
            int failed = atEnd != 0 || !ZSTD_isError(pastEnd);
            if (!failed) {
                /* offset + len wraps around to 0 */
                size_t const wrapped = ZSTD_seekable_decompress(stream, outBuffer, sizeof(outBuffer), 0ULL - sizeof(outBuffer));
                failed = !ZSTD_isError(wrapped);
            }
            if (failed) {
                free(seekBuffer);
                ZSTD_seekable_freeCStream(zscs);
                ZSTD_seekable_free(stream);
                goto _test_error;
            }
        }

        free(seekBuffer);
        ZSTD_seekable_freeCStream(zscs);
        ZSTD_seekable_free(stream);
    }
    printf("Success!\n");

    printf("Test %u - reject seek-table decompressed-size mismatches: ", testNb++);
    {   unsigned const actualSizes[] = {1, 0};
        unsigned checksumFlag;
        for (checksumFlag = 0; checksumFlag < 2; ++checksumFlag) {
            size_t frameCase;
            for (frameCase = 0; frameCase < sizeof(actualSizes) / sizeof(actualSizes[0]); ++frameCase) {
                unsigned const actualSize = actualSizes[frameCase];
                unsigned extraSize;
                for (extraSize = 0; extraSize < 2; ++extraSize) {
                    char const data[] = "A";
                    unsigned char archive[128];
                    unsigned const declaredSize = actualSize + extraSize;
                    size_t const cSize = ZSTD_compress(archive, sizeof(archive), data, actualSize, 1);
                    ZSTD_frameLog* const log = ZSTD_seekable_createFrameLog((int)checksumFlag);
                    ZSTD_outBuffer seekTable = {archive, sizeof(archive), cSize};
                    unsigned sourceMode;
                    assert(!ZSTD_isError(cSize));
                    assert(log != NULL);
                    {   size_t const status = ZSTD_seekable_logFrame(log, (unsigned)cSize, declaredSize,
                                (unsigned)XXH64(data, actualSize, 0));
                        assert(!ZSTD_isError(status));
                    }
                    {   size_t const status = ZSTD_seekable_writeSeekTable(log, &seekTable);
                        assert(status == 0);
                    }
                    ZSTD_seekable_freeFrameLog(log);

                    /* The frame and checksum are valid; only its advertised
                     * decompressed size is wrong when extraSize is 1. */
                    for (sourceMode = 0; sourceMode < 3; ++sourceMode) {
                        ZSTD_seekable* const stream = ZSTD_seekable_create();
                        buffWrapperWithTotal_t buff = {archive, seekTable.pos, 0, 0};
                        FILE* file = NULL;
                        char out[2];
                        size_t initStatus;
                        unsigned attempt;
                        int failed;
                        assert(stream != NULL);
                        if (sourceMode == 0) {
                            file = tmpfile();
                            if (file == NULL || fwrite(archive, 1, seekTable.pos, file) != seekTable.pos || fflush(file) != 0) {
                                if (file != NULL) fclose(file);
                                ZSTD_seekable_free(stream);
                                goto _test_error;
                            }
                            initStatus = ZSTD_seekable_initFile(stream, file);
                        } else if (sourceMode == 1) {
                            initStatus = ZSTD_seekable_initBuff(stream, archive, seekTable.pos);
                        } else {
                            ZSTD_seekable_customFile const src = {&buff, &readBuffWithTotal, &seekBuffWithTotal};
                            initStatus = ZSTD_seekable_initAdvanced(stream, src);
                        }
                        failed = ZSTD_isError(initStatus) != 0;
                        for (attempt = 0; !failed && attempt < 2; ++attempt) {
                            size_t const status = ZSTD_seekable_decompress(stream, out, declaredSize, 0);
                            if (extraSize) {
                                failed = ZSTD_getErrorCode(status) != ZSTD_error_corruption_detected;
                            } else {
                                failed = status != actualSize || memcmp(out, data, actualSize) != 0;
                            }
                        }
                        ZSTD_seekable_free(stream);
                        if (file != NULL) fclose(file);
                        if (failed) goto _test_error;
                    }
                }
            }
        }
    }
    printf("Success!\n");

    printf("Test %u - retry and recover after a failed frame seek: ", testNb++);
    {   /* A valid raw zstd frame containing "abcdefg", followed by a corrupt
         * seek table. Frame 1 is claimed to start at compressed offset 4096,
         * beyond this 65-byte input. Its decompressed range is [7, 10). */
        const uint8_t compressed_data[] = {
            0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x07, 0x39, 0x00, 0x00,
            'a', 'b', 'c', 'd', 'e', 'f', 'g',
            0x5e, 0x2a, 0x4d, 0x18, 0x29, 0x00, 0x00, 0x00,
            0x00, 0x10, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00,
            0x0a, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
            0x0a, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
            0x0a, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
            0x04, 0x00, 0x00, 0x00, 0x00, 0xb1, 0xea, 0x92, 0x8f,
        };
        struct {
            unsigned long long offset;
            size_t size;
            const char* expected;
        } const tests[] = {
            {8, 1, NULL}, /* first seek fails before input is initialized */
            {8, 1, NULL}, /* retry the same request */
            {9, 1, NULL}, /* seek forward within the same frame */
            {7, 1, NULL}, /* seek to the start of the same frame */
            {0, 1, "a"}, /* recover by reading the valid first frame */
            {8, 1, NULL}, /* failed seek with an initialized decoder */
            {8, 1, NULL},
            {1, 6, "bcdefg"}, /* resume the previously valid frame */
        };
        unsigned useCustomSource;
        for (useCustomSource = 0; useCustomSource < 2; ++useCustomSource) {
            char outBuffer[7];
            buffWrapperWithTotal_t buff = {compressed_data, sizeof(compressed_data), 0, 0};
            ZSTD_seekable* const stream = ZSTD_seekable_create();
            size_t initStatus;
            size_t idx;
            int failed;
            assert(stream != NULL);
            if (useCustomSource) {
                ZSTD_seekable_customFile const src = {&buff, &readBuffWithTotal, &seekBuffWithTotal};
                initStatus = ZSTD_seekable_initAdvanced(stream, src);
            } else {
                initStatus = ZSTD_seekable_initBuff(stream, compressed_data, sizeof(compressed_data));
            }
            failed = ZSTD_isError(initStatus) || ZSTD_seekable_getNumFrames(stream) != 4;
            for (idx = 0; !failed && idx < sizeof(tests) / sizeof(tests[0]); ++idx) {
                size_t const status = ZSTD_seekable_decompress(stream, outBuffer, tests[idx].size, tests[idx].offset);
                if (tests[idx].expected == NULL) {
                    failed = ZSTD_getErrorCode(status) != ZSTD_error_seekableIO;
                } else {
                    failed = status != tests[idx].size || memcmp(outBuffer, tests[idx].expected, tests[idx].size) != 0;
                }
            }
            ZSTD_seekable_free(stream);
            if (failed) goto _test_error;
        }
    }
    printf("Success!\n");

    printf("Test %u - recover after decompression errors: ", testNb++);
    if (testRecoveryAfterErrors(11, 0)) goto _test_error;
    if (testRecoveryAfterErrors(10, 1)) goto _test_error;
    printf("Success!\n");

    printf("Test %u - repeated initialization across source types: ", testNb++);
    if (!testRepeatedInit()) goto _test_error;
    printf("Success!\n");

    printf("Test %u - failed initialization and recovery: ", testNb++);
    if (!testFailedInit()) goto _test_error;
    printf("Success!\n");

    printf("Test %u - validate seek table headers and null sources: ", testNb++);
    if (!testSeekTableValidation()) goto _test_error;
    printf("Success!\n");

    printf("Test %u - normalize checksumFlag and resume seek table writes: ", testNb++);
    if (!testChecksumFlagAndSeekTableWrites()) goto _test_error;
    printf("Success!\n");

    printf("Test %u - reject out-of-bounds stream buffers: ", testNb++);
    if (!testCompressorBufferBounds()) goto _test_error;
    printf("Success!\n");

    /* TODO: Add more tests */
    printf("Finished tests\n");
    return 0;

_test_error:
    printf("test failed! Exiting..\n");
    return 1;
}
