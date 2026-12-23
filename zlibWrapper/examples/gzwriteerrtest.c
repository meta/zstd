/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */

/* gzwriteerrtest : check that a failed gzwrite() leaves no pointer to the
 * caller's buffer behind.
 *
 * gzwrite() compresses a buffer at least as large as its input buffer straight
 * from the caller's memory. The file here is opened on a read-only descriptor,
 * so writing the compressed data fails while part of the caller's buffer is
 * still unread. After gzclearerr(), gzprintf() must format into the library's
 * own input buffer, not after the end of the caller's buffer
 * (zlib CVE-2026-85091). The bytes after the caller's buffer are a guard area,
 * which must be left untouched.
 */

#define _POSIX_SOURCE /* open */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#if defined(_WIN32)
#  include <io.h>
#  define OPEN_READ_ONLY(path) _open(path, _O_RDONLY)
#else
#  define OPEN_READ_ONLY(path) open(path, O_RDONLY)
#endif
#define ZLIB_CONST
#define Z_PREFIX
#include "zlib.h"

#define DATA_SIZE  (1U << 20)   /* far above the 8 KB input buffer */
#define GUARD_SIZE (1U << 16)   /* covers everything gzprintf() writes */
#define GUARD_BYTE 0xA5
#define MESSAGE    "after the error"

/* incompressible data, so that the output buffer fills and gets written */
static void fillRandom(unsigned char* buf, unsigned size)
{
    unsigned x = 2463534242U;
    unsigned i;
    for (i = 0; i < size; i++) {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        buf[i] = (unsigned char)(x >> 24);
    }
}

static int check(const char* name, unsigned char* block)
{
    gzFile file;
    int fd, written, printed;
    unsigned i, changed;
    FILE* const f = fopen(name, "wb");

    if (f == NULL || fclose(f) != 0) {
        fprintf(stderr, "gzwriteerrtest: cannot create %s\n", name);
        return 1;
    }
    /* every write() to this descriptor fails */
    fd = OPEN_READ_ONLY(name);
    if (fd < 0) {
        fprintf(stderr, "gzwriteerrtest: cannot open %s for reading\n", name);
        return 1;
    }
    file = gzdopen(fd, "wb");
    if (file == NULL) {
        fprintf(stderr, "gzwriteerrtest: gzdopen failed\n");
        return 1;
    }

    written = gzwrite(file, block, DATA_SIZE);
    if (written != 0) {
        fprintf(stderr, "gzwriteerrtest: gzwrite to a read-only file returned %d, not 0\n", written);
        gzclose(file);
        return 1;
    }

    gzclearerr(file);
    printed = gzprintf(file, "%s", MESSAGE);
    changed = 0;
    for (i = 0; i < GUARD_SIZE; i++)
        changed += (block[DATA_SIZE + i] != GUARD_BYTE);
    if (changed) {
        fprintf(stderr, "gzwriteerrtest: gzprintf changed %u bytes after the end "
                        "of the buffer given to the failed gzwrite\n", changed);
        gzclose(file);
        return 1;
    }
    if (printed != (int)strlen(MESSAGE)) {
        fprintf(stderr, "gzwriteerrtest: gzprintf after gzclearerr returned %d, not %d\n",
                        printed, (int)strlen(MESSAGE));
        gzclose(file);
        return 1;
    }

    /* the final flush cannot be written either : only the memory is released */
    (void)gzclose(file);
    return 0;
}

int main(int argc, char** argv)
{
    const char* const name = (argc > 1) ? argv[1] : "gzwriteerrtest.tmp";
    unsigned char* const block = (unsigned char*)malloc(DATA_SIZE + GUARD_SIZE);
    int result;

    if (block == NULL) {
        fprintf(stderr, "gzwriteerrtest: out of memory\n");
        return 1;
    }
    fillRandom(block, DATA_SIZE);
    memset(block + DATA_SIZE, GUARD_BYTE, GUARD_SIZE);

    result = check(name, block);
    free(block);
    remove(name);
    if (result == 0)
        printf("gzwriteerrtest OK : no write after the end of the caller's buffer\n");
    return result;
}
