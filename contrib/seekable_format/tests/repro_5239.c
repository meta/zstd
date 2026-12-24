/*
 * Reproducer for issue #5239: seekable_format does not verify the frame
 * checksum when a frame ends in an empty last block (content size a multiple
 * of 128 KiB). Taken from the issue report.
 *
 * From the repo root:
 *   make -C lib libzstd.a
 *   gcc -DXXH_NAMESPACE=ZSTD_ -Ilib -Ilib/common -Icontrib/seekable_format \
 *       contrib/seekable_format/tests/repro_5239.c \
 *       contrib/seekable_format/zstdseek_*.c lib/libzstd.a -o repro_5239
 *   ./repro_5239
 *
 * Expected once fixed: both sizes report "Data corruption detected".
 * Exit status: 0 if both detect the corruption, 1 otherwise.
 */
#include <stdio.h>
#include <string.h>
#include "zstd.h"
#include "zstd_seekable.h"

#define MAXSIZE (128 * 1024)
static unsigned char src[MAXSIZE], out[MAXSIZE], cmp[2 * MAXSIZE];

static int test(size_t size)
{
    ZSTD_seekable_CStream* zcs = ZSTD_seekable_createCStream();
    ZSTD_seekable* zs = ZSTD_seekable_create();
    ZSTD_inBuffer in = { src, size, 0 };
    ZSTD_outBuffer dst = { cmp, sizeof(cmp), 0 };
    size_t r;

    ZSTD_seekable_initCStream(zcs, 1, 1 /* checksumFlag */, 0);
    while (in.pos < in.size) ZSTD_seekable_compressStream(zcs, &dst, &in);
    while (ZSTD_seekable_endStream(zcs, &dst)) {}

    cmp[1000] ^= 1;   /* corrupt one byte of content */
    ZSTD_seekable_initBuff(zs, cmp, dst.pos);
    r = ZSTD_seekable_decompressFrame(zs, out, size, 0);
    printf("%zu bytes: %s, output %s\n", size,
           ZSTD_isError(r) ? ZSTD_getErrorName(r) : "no error",
           memcmp(src, out, size) ? "differs" : "matches");
    ZSTD_seekable_free(zs);
    ZSTD_seekable_freeCStream(zcs);
    return ZSTD_getErrorCode(r) == ZSTD_error_corruption_detected;
}

int main(void)
{
    unsigned x = 1;
    size_t i;
    int ok = 1;
    for (i = 0; i < MAXSIZE; i++) {   /* incompressible data */
        x = x * 1103515245u + 12345u;
        src[i] = (unsigned char)(x >> 16);
    }
    ok &= test(MAXSIZE - 1);
    ok &= test(MAXSIZE);
    return ok ? 0 : 1;
}
