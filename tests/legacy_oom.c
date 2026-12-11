/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */

/* OOM regression checks for the legacy buffered decoders. */
int zstd_legacy_reference_main(void);
#define main zstd_legacy_reference_main
#include "legacy.c"
#undef main

#include "zstd_v04.h"
#include "zstd_v05.h"
#include "zstd_v06.h"
#include "zstd_v07.h"

static int failAfter = -1;
static int failTriggered;

void* __real_malloc(size_t size);
void* __wrap_malloc(size_t size);

void* __wrap_malloc(size_t size)
{
    if (failAfter > 0) {
        --failAfter;
        if (failAfter == 0) {
            failAfter = -1;
            failTriggered = 1;
            return NULL;
        }
    }
    return __real_malloc(size);
}

#define DEFINE_API(v) \
static void* create_v##v(void) { return ZBUFFv##v##_createDCtx(); } \
static size_t free_v##v(void* p) { return ZBUFFv##v##_freeDCtx((ZBUFFv##v##_DCtx*)p); } \
static size_t init_v##v(void* p) { return ZBUFFv##v##_decompressInit((ZBUFFv##v##_DCtx*)p); } \
static size_t continue_v##v(void* p, void* dst, size_t* dstSize, const void* src, size_t* srcSize) { \
    return ZBUFFv##v##_decompressContinue((ZBUFFv##v##_DCtx*)p, dst, dstSize, src, srcSize); \
} \
static unsigned isError_v##v(size_t code) { return ZBUFFv##v##_isError(code); }

DEFINE_API(04)
DEFINE_API(05)
DEFINE_API(06)
DEFINE_API(07)

struct legacyApi {
    const char* name;
    const char* frame;
    size_t frameSize;
    void* (*create)(void);
    size_t (*destroy)(void*);
    size_t (*init)(void*);
    size_t (*continueDecompress)(void*, void*, size_t*, const void*, size_t*);
    unsigned (*isError)(size_t);
};

static int testContextAllocationFailure(const struct legacyApi* api)
{
    void* ctx;
    failTriggered = 0;
    failAfter = 2;  /* outer context succeeds, inner decoder allocation fails */
    ctx = api->create();
    failAfter = -1;
    if (!failTriggered || ctx != NULL) {
        DISPLAY("%s context allocation failure check failed\n", api->name);
        if (ctx != NULL) api->destroy(ctx);
        return 1;
    }
    return 0;
}

static int testBufferAllocationFailure(const struct legacyApi* api, int failNth)
{
    void* const ctx = api->create();
    char output[8192];
    size_t dstSize;
    size_t srcSize;
    size_t result;
    int failed = 0;

    if (ctx == NULL || api->isError(api->init(ctx))) {
        DISPLAY("%s context initialization failed\n", api->name);
        if (ctx != NULL) api->destroy(ctx);
        return 1;
    }

    failTriggered = 0;
    failAfter = failNth;
    dstSize = sizeof(output);
    srcSize = api->frameSize;
    result = api->continueDecompress(ctx, output, &dstSize, api->frame, &srcSize);
    failAfter = -1;
    if (!failTriggered || !api->isError(result)) {
        DISPLAY("%s expected allocation failure at allocation %d\n", api->name, failNth);
        failed = 1;
        goto cleanup;
    }

    /* The API supports reinitializing a streaming context for a new frame. */
    if (api->isError(api->init(ctx))) {
        DISPLAY("%s context reinitialization after OOM failed\n", api->name);
        failed = 1;
        goto cleanup;
    }
    dstSize = sizeof(output);
    srcSize = api->frameSize;
    result = api->continueDecompress(ctx, output, &dstSize, api->frame, &srcSize);
    if (api->isError(result) || dstSize != strlen(BLOCK) || memcmp(output, BLOCK, dstSize) != 0) {
        DISPLAY("%s failed to decode after OOM and reinitialization\n", api->name);
        failed = 1;
    }

cleanup:
    api->destroy(ctx);
    return failed;
}

int main(void)
{
    const struct legacyApi apis[] = {
        {"v0.4", FRAME_V04, FRAME_V04_SIZE, create_v04, free_v04, init_v04, continue_v04, isError_v04},
        {"v0.5", FRAME_V05, FRAME_V05_SIZE, create_v05, free_v05, init_v05, continue_v05, isError_v05},
        {"v0.6", FRAME_V06, FRAME_V06_SIZE, create_v06, free_v06, init_v06, continue_v06, isError_v06},
        {"v0.7", FRAME_V07, FRAME_V07_SIZE, create_v07, free_v07, init_v07, continue_v07, isError_v07}
    };
    size_t i;
    int errors = 0;

    for (i = 0; i < sizeof(apis) / sizeof(apis[0]); ++i) {
        errors += testContextAllocationFailure(&apis[i]);
        errors += testBufferAllocationFailure(&apis[i], 1);
        errors += testBufferAllocationFailure(&apis[i], 2);
    }
    if (errors == 0) DISPLAY("Legacy OOM regression checks OK\n");
    return errors != 0;
}
