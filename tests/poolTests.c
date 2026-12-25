/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */


#include "pool.h"
#include "threading.h"
#include "util.h"
#include "timefn.h"
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>

#define ASSERT_TRUE(p)                                                       \
  do {                                                                       \
    if (!(p)) {                                                              \
      return 1;                                                              \
    }                                                                        \
  } while (0)
#define ASSERT_FALSE(p) ASSERT_TRUE(!(p))
#define ASSERT_EQ(lhs, rhs) ASSERT_TRUE((lhs) == (rhs))

struct data {
  ZSTD_pthread_mutex_t mutex;
  unsigned data[16];
  size_t i;
};

static void fn(void *opaque)
{
  struct data *data = (struct data *)opaque;
  ZSTD_pthread_mutex_lock(&data->mutex);
  data->data[data->i] = (unsigned)(data->i);
  ++data->i;
  ZSTD_pthread_mutex_unlock(&data->mutex);
}

static int testOrder(size_t numThreads, size_t queueSize)
{
  struct data data;
  POOL_ctx* const ctx = POOL_create(numThreads, queueSize);
  ASSERT_TRUE(ctx);
  data.i = 0;
  ASSERT_FALSE(ZSTD_pthread_mutex_init(&data.mutex, NULL));
  { size_t i;
    for (i = 0; i < 16; ++i) {
      POOL_add(ctx, &fn, &data);
    }
  }
  POOL_free(ctx);
  ASSERT_EQ(16, data.i);
  { size_t i;
    for (i = 0; i < data.i; ++i) {
      ASSERT_EQ(i, data.data[i]);
    }
  }
  ZSTD_pthread_mutex_destroy(&data.mutex);
  return 0;
}


/* --- test deadlocks --- */

static void waitFn(void *opaque) {
  (void)opaque;
  UTIL_sleepMilli(1);
}

/* Tests for deadlock */
static int testWait(size_t numThreads, size_t queueSize) {
  struct data data;
  POOL_ctx* const ctx = POOL_create(numThreads, queueSize);
  ASSERT_TRUE(ctx);
  { size_t i;
    for (i = 0; i < 16; ++i) {
        POOL_add(ctx, &waitFn, &data);
    }
  }
  POOL_free(ctx);
  return 0;
}


/* --- test POOL_resize() --- */

typedef struct {
    ZSTD_pthread_mutex_t mut;
    int countdown;
    int val;
    int max;
    ZSTD_pthread_cond_t cond;
} poolTest_t;

static void waitLongFn(void *opaque) {
  poolTest_t* const test = (poolTest_t*) opaque;
  ZSTD_pthread_mutex_lock(&test->mut);
  test->val++;
  if (test->val > test->max)
      test->max = test->val;
  ZSTD_pthread_mutex_unlock(&test->mut);

  UTIL_sleepMilli(10);

  ZSTD_pthread_mutex_lock(&test->mut);
  test->val--;
  test->countdown--;
  if (test->countdown == 0)
      ZSTD_pthread_cond_signal(&test->cond);
  ZSTD_pthread_mutex_unlock(&test->mut);
}

static int testThreadReduction_internal(POOL_ctx* ctx, poolTest_t test)
{
    int const nbWaits = 16;

    test.countdown = nbWaits;
    test.val = 0;
    test.max = 0;

    {   int i;
        for (i=0; i<nbWaits; i++)
            POOL_add(ctx, &waitLongFn, &test);
    }
    ZSTD_pthread_mutex_lock(&test.mut);
    while (test.countdown > 0)
        ZSTD_pthread_cond_wait(&test.cond, &test.mut);
    ASSERT_EQ(test.val, 0);
    ASSERT_EQ(test.max, 4);
    ZSTD_pthread_mutex_unlock(&test.mut);

    ASSERT_EQ( POOL_resize(ctx, 2/*nbThreads*/) , 0 );
    test.countdown = nbWaits;
    test.val = 0;
    test.max = 0;
    {   int i;
        for (i=0; i<nbWaits; i++)
            POOL_add(ctx, &waitLongFn, &test);
    }
    ZSTD_pthread_mutex_lock(&test.mut);
    while (test.countdown > 0)
        ZSTD_pthread_cond_wait(&test.cond, &test.mut);
    ASSERT_EQ(test.val, 0);
    ASSERT_EQ(test.max, 2);
    ZSTD_pthread_mutex_unlock(&test.mut);

    return 0;
}

static int testThreadReduction(void) {
    int result;
    poolTest_t test;
    POOL_ctx* const ctx = POOL_create(4 /*nbThreads*/, 2 /*queueSize*/);

    ASSERT_TRUE(ctx);

    memset(&test, 0, sizeof(test));
    ASSERT_FALSE( ZSTD_pthread_mutex_init(&test.mut, NULL) );
    ASSERT_FALSE( ZSTD_pthread_cond_init(&test.cond, NULL) );

    result = testThreadReduction_internal(ctx, test);

    ZSTD_pthread_mutex_destroy(&test.mut);
    ZSTD_pthread_cond_destroy(&test.cond);
    POOL_free(ctx);

    return result;
}


/* --- test abrupt ending --- */

typedef struct {
    ZSTD_pthread_mutex_t mut;
    int val;
} abruptEndCanary_t;

static void waitIncFn(void *opaque) {
  abruptEndCanary_t* test = (abruptEndCanary_t*) opaque;
  UTIL_sleepMilli(10);
  ZSTD_pthread_mutex_lock(&test->mut);
  test->val = test->val + 1;
  ZSTD_pthread_mutex_unlock(&test->mut);
}

static int testAbruptEnding_internal(abruptEndCanary_t test)
{
    int const nbWaits = 16;

    POOL_ctx* const ctx = POOL_create(3 /*numThreads*/, nbWaits /*queueSize*/);
    ASSERT_TRUE(ctx);
    test.val = 0;

    {   int i;
        for (i=0; i<nbWaits; i++)
            POOL_add(ctx, &waitIncFn, &test);  /* all jobs pushed into queue */
    }
    ASSERT_EQ( POOL_resize(ctx, 1 /*numThreads*/) , 0 );   /* downsize numThreads, to try to break end condition */

    POOL_free(ctx);  /* must finish all jobs in queue before giving back control */
    ASSERT_EQ(test.val, nbWaits);
    return 0;
}

static int testAbruptEnding(void) {
    int result;
    abruptEndCanary_t test;

    memset(&test, 0, sizeof(test));
    ASSERT_FALSE( ZSTD_pthread_mutex_init(&test.mut, NULL) );

    result = testAbruptEnding_internal(test);

    ZSTD_pthread_mutex_destroy(&test.mut);
    return result;
}

#ifdef ZSTD_MULTITHREAD
typedef struct {
    int allowAlloc;
    size_t allocCalls;
    size_t freeCalls;
} poolAllocTracker_t;

static void* trackedAlloc(void* opaque, size_t size) {
    poolAllocTracker_t* const tr = (poolAllocTracker_t*)opaque;
    tr->allocCalls++;
    if (!tr->allowAlloc) return NULL;
    return malloc(size);
}

static void trackedFree(void* opaque, void* address) {
    poolAllocTracker_t* const tr = (poolAllocTracker_t*)opaque;
    if (address != NULL) tr->freeCalls++;
    free(address);
}

typedef struct {
    ZSTD_pthread_mutex_t mut;
    ZSTD_pthread_cond_t startedCond;
    ZSTD_pthread_cond_t releaseCond;
    int started;
    int release;
} blockingJob_t;

static void blockingFn(void* opaque) {
    blockingJob_t* const job = (blockingJob_t*)opaque;
    ZSTD_pthread_mutex_lock(&job->mut);
    job->started = 1;
    ZSTD_pthread_cond_signal(&job->startedCond);
    while (!job->release) {
        ZSTD_pthread_cond_wait(&job->releaseCond, &job->mut);
    }
    ZSTD_pthread_mutex_unlock(&job->mut);
}

static int testSizeOverflowAndResizeOOM(void) {
    poolAllocTracker_t tr;
    ZSTD_customMem customMem;
    POOL_ctx* ctx;
    blockingJob_t bjob;
    size_t const maxQueueJobs = (size_t)-1 / (sizeof(POOL_function) + sizeof(void*));
    size_t const overflowThreads = ((size_t)-1 / sizeof(ZSTD_pthread_t)) + 1;

    tr.allowAlloc = 0;
    tr.allocCalls = 0;
    tr.freeCalls = 0;
    customMem.customAlloc = trackedAlloc;
    customMem.customFree = trackedFree;
    customMem.opaque = &tr;

    /* Must reject overflowing queueSize and numThreads before allocating */
    ASSERT_TRUE(POOL_create_advanced(1, (size_t)-1, customMem) == NULL);
    ASSERT_EQ(tr.allocCalls, 0);
    ASSERT_TRUE(POOL_create_advanced(1, maxQueueJobs, customMem) == NULL);
    ASSERT_EQ(tr.allocCalls, 0);
    ASSERT_TRUE(POOL_create_advanced(overflowThreads, 0, customMem) == NULL);
    ASSERT_EQ(tr.allocCalls, 0);

    /* Create a 1-thread pool with queueSize == 0 (internal queueSize == 1) */
    tr.allowAlloc = 1;
    ctx = POOL_create_advanced(1, 0, customMem);
    ASSERT_TRUE(ctx != NULL);

    /* Overflowing resize must fail without attempting allocation */
    {   size_t const allocsBefore = tr.allocCalls;
        ASSERT_EQ(POOL_resize(ctx, overflowThreads), 1);
        ASSERT_EQ(tr.allocCalls, allocsBefore);
    }

    /* Failed resize on OOM must not leave threadLimit > threadCapacity */
    tr.allowAlloc = 0;
    ASSERT_EQ(POOL_resize(ctx, 4), 1);

    /* Deterministically verify threadLimit stayed 1: while the sole worker is
     * busy on a queueSize==0 pool, isQueueFull() must report full (tryAdd==0). */
    memset(&bjob, 0, sizeof(bjob));
    ASSERT_FALSE(ZSTD_pthread_mutex_init(&bjob.mut, NULL));
    ASSERT_FALSE(ZSTD_pthread_cond_init(&bjob.startedCond, NULL));
    ASSERT_FALSE(ZSTD_pthread_cond_init(&bjob.releaseCond, NULL));

    POOL_add(ctx, &blockingFn, &bjob);
    ZSTD_pthread_mutex_lock(&bjob.mut);
    while (!bjob.started) {
        ZSTD_pthread_cond_wait(&bjob.startedCond, &bjob.mut);
    }
    ZSTD_pthread_mutex_unlock(&bjob.mut);

    ASSERT_EQ(POOL_tryAdd(ctx, &waitFn, NULL), 0);

    ZSTD_pthread_mutex_lock(&bjob.mut);
    bjob.release = 1;
    ZSTD_pthread_cond_signal(&bjob.releaseCond);
    ZSTD_pthread_mutex_unlock(&bjob.mut);

    POOL_free(ctx);
    ZSTD_pthread_cond_destroy(&bjob.releaseCond);
    ZSTD_pthread_cond_destroy(&bjob.startedCond);
    ZSTD_pthread_mutex_destroy(&bjob.mut);
    ASSERT_EQ(tr.freeCalls, tr.allocCalls - 1); /* 1 failed resize alloc returned NULL */
    return 0;
}
#endif



/* --- test launcher --- */

int main(int argc, const char **argv) {
  size_t numThreads;
  (void)argc;
  (void)argv;

  if (POOL_create(0, 1)) {   /* should not be possible */
    printf("FAIL: should not create POOL with 0 threads\n");
    return 1;
  }

  for (numThreads = 1; numThreads <= 4; ++numThreads) {
    size_t queueSize;
    for (queueSize = 0; queueSize <= 2; ++queueSize) {
      printf("queueSize==%u, numThreads=%u \n",
            (unsigned)queueSize, (unsigned)numThreads);
      if (testOrder(numThreads, queueSize)) {
        printf("FAIL: testOrder\n");
        return 1;
      }
      printf("SUCCESS: testOrder\n");
      if (testWait(numThreads, queueSize)) {
        printf("FAIL: testWait\n");
        return 1;
      }
      printf("SUCCESS: testWait\n");
    }
  }

  if (testThreadReduction()) {
      printf("FAIL: thread reduction not effective \n");
      return 1;
  } else {
      printf("SUCCESS: thread reduction effective \n");
  }

  if (testAbruptEnding()) {
      printf("FAIL: jobs in queue not completed on early end \n");
      return 1;
  } else {
      printf("SUCCESS: all jobs in queue completed on early end \n");
  }

#ifdef ZSTD_MULTITHREAD
  if (testSizeOverflowAndResizeOOM()) {
      printf("FAIL: testSizeOverflowAndResizeOOM \n");
      return 1;
  } else {
      printf("SUCCESS: testSizeOverflowAndResizeOOM \n");
  }
#endif

  printf("PASS: all POOL tests\n");

  return 0;
}
