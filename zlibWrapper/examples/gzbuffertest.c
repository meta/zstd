/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */

/* gzbuffertest : check gz* calls that used buffers or streams before they
 * were set up.
 *
 * The gz* buffers are allocated lazily, on the first read or write.
 * - a forward gzseek() on a file opened for writing, followed by gzclose(),
 *   gzputc(), gzflush() or gzsetparams(), compressed the freshly allocated,
 *   uninitialized input buffer instead of zeros ;
 * - gzungetc() right after gzopen() wrote one byte through the output buffer
 *   pointer, which was not initialized yet ;
 * - gzsetparams() on a transparent ("T") write called deflateParams() on a
 *   deflate stream that transparent mode never initializes.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define ZLIB_CONST
#define Z_PREFIX
#include "zlib.h"

#define SKIP_SIZE 4096
#define DIRTY_SIZE (2 * 8192)   /* size of the gz* input buffer by default */

/* Leave non-zero bytes in freed heap memory, so that reading uninitialized
 * memory is more likely to show up as non-zero data. */
static void dirtyHeap(void)
{
    char* const p = (char*)malloc(DIRTY_SIZE);
    volatile unsigned char* const vp = (volatile unsigned char*)p;
    size_t i;
    if (p == NULL) return;
    /* volatile stores, so the compiler cannot drop the fill before free() */
    for (i = 0; i < DIRTY_SIZE; i++) vp[i] = 0xA5;
    free(p);
}

typedef enum { end_close, end_putc, end_flush, end_setparams } endMode_e;

/* gzseek() forward before any data is written : the gap must hold zeros. */
static int checkZeroFill(const char* path, endMode_e endMode)
{
    unsigned char buf[SKIP_SIZE + 16];
    size_t expected = SKIP_SIZE;
    int n, i;
    gzFile file;

    dirtyHeap();
    file = gzopen(path, "wb");
    if (file == NULL) {
        fprintf(stderr, "gzbuffertest: gzopen failed\n");
        return 1;
    }
    if (gzseek(file, SKIP_SIZE, SEEK_CUR) != SKIP_SIZE) {
        fprintf(stderr, "gzbuffertest: gzseek failed\n");
        gzclose(file);
        return 1;
    }
    switch (endMode) {
    case end_putc:
        if (gzputc(file, 'x') != 'x') {
            fprintf(stderr, "gzbuffertest: gzputc failed\n");
            gzclose(file);
            return 1;
        }
        expected++;
        break;
    case end_flush:
        if (gzflush(file, Z_SYNC_FLUSH) != Z_OK) {
            fprintf(stderr, "gzbuffertest: gzflush failed\n");
            gzclose(file);
            return 1;
        }
        break;
    case end_setparams:
        if (gzsetparams(file, 1, Z_DEFAULT_STRATEGY) != Z_OK) {
            fprintf(stderr, "gzbuffertest: gzsetparams failed\n");
            gzclose(file);
            return 1;
        }
        break;
    case end_close:
    default:
        break;
    }
    if (gzclose(file) != Z_OK) {
        fprintf(stderr, "gzbuffertest: gzclose failed\n");
        return 1;
    }

    file = gzopen(path, "rb");
    if (file == NULL) {
        fprintf(stderr, "gzbuffertest: gzopen for reading failed\n");
        return 1;
    }
    n = gzread(file, buf, (unsigned)sizeof(buf));
    gzclose(file);
    if (n != (int)expected) {
        fprintf(stderr, "gzbuffertest: read back %d bytes, expected %u (mode %d)\n",
                n, (unsigned)expected, (int)endMode);
        return 1;
    }
    for (i = 0; i < SKIP_SIZE; i++) {
        if (buf[i] != 0) {
            fprintf(stderr, "gzbuffertest: byte %d of the zero fill is 0x%02X (mode %d)\n",
                    i, buf[i], (int)endMode);
            return 1;
        }
    }
    if (endMode == end_putc && buf[SKIP_SIZE] != 'x') {
        fprintf(stderr, "gzbuffertest: byte written by gzputc() is lost\n");
        return 1;
    }
    return 0;
}

/* gzungetc() as the first call after gzopen() must push the byte back. */
static int checkUngetcAfterOpen(const char* path)
{
    gzFile file = gzopen(path, "wb");
    if (file == NULL || gzwrite(file, "abc", 3) != 3 || gzclose(file) != Z_OK) {
        fprintf(stderr, "gzbuffertest: writing the gzungetc input failed\n");
        return 1;
    }
    file = gzopen(path, "rb");
    if (file == NULL) {
        fprintf(stderr, "gzbuffertest: gzopen for reading failed\n");
        return 1;
    }
    if (gzungetc('z', file) != 'z') {
        fprintf(stderr, "gzbuffertest: gzungetc after gzopen failed\n");
        gzclose(file);
        return 1;
    }
    {   char buf[8];
        int const n = gzread(file, buf, (unsigned)sizeof(buf));
        gzclose(file);
        if (n != 4 || memcmp(buf, "zabc", 4) != 0) {
            fprintf(stderr, "gzbuffertest: gzungetc after gzopen read back %d bytes\n", n);
            return 1;
        }
    }
    return 0;
}

/* gzsetparams() has no deflate stream to change in a transparent write. */
static int checkSetparamsTransparent(const char* path)
{
    gzFile const file = gzopen(path, "wbT");
    int ret;
    if (file == NULL) {
        fprintf(stderr, "gzbuffertest: gzopen \"wbT\" failed\n");
        return 1;
    }
    if (gzwrite(file, "abc", 3) != 3) {
        fprintf(stderr, "gzbuffertest: transparent gzwrite failed\n");
        gzclose(file);
        return 1;
    }
    ret = gzsetparams(file, 9, Z_DEFAULT_STRATEGY);
    gzclose(file);
    if (ret != Z_STREAM_ERROR) {
        fprintf(stderr, "gzbuffertest: gzsetparams on a transparent write returned %d\n", ret);
        return 1;
    }
    return 0;
}

int main(int argc, char** argv)
{
    const char* const name = (argc > 1) ? argv[1] : "gzbuffertest.tmp";
    int error = 0;

    error |= checkZeroFill(name, end_close);
    error |= checkZeroFill(name, end_putc);
    error |= checkZeroFill(name, end_flush);
    error |= checkZeroFill(name, end_setparams);
    error |= checkUngetcAfterOpen(name);
    error |= checkSetparamsTransparent(name);
    remove(name);

    if (error) return 1;
    printf("gzbuffertest OK\n");
    return 0;
}
