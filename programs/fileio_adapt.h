/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 * You may select, at your option, one of the above-listed licenses.
 */

/* fileio_adapt.h : compression level controller of `--adapt`
 *
 * During multi-threaded compression, the main thread only does 3 things :
 * it reads input, it waits for compression (inside ZSTD_compressStream2(), when no input can be ingested),
 * and it writes output. Its time is therefore a direct measure of the bottleneck :
 * - while it waits for compression, compression is the bottleneck => level goes down
 * - otherwise, input or output is the bottleneck, and compression has some slack => level goes up
 *
 * The controller keeps the share of time spent waiting for compression within a band :
 * above FIO_ADAPT_WAIT_HIGH, the level goes down, by several levels when waiting most of the time,
 * below FIO_ADAPT_WAIT_LOW, the level goes up by 1. In between, it stays.
 *
 * A new level only applies to jobs created after the change, and each worker holds a job at the previous level.
 * So after a change, the controller lets nbWorkers+1 jobs start before measuring again.
 *
 * Workers tend to complete jobs together, so waiting comes in bursts, one job duration apart.
 * Waiting observed in any window is real, so going down only needs a short window (FIO_ADAPT_WINDOW_MIN_MICRO).
 * But a short window can fall between 2 bursts : going up needs a window covering nbWorkers new jobs.
 *
 * Input buffers delay the effect of a level which is slightly too slow, so climbing tends to overshoot :
 * when the level has to go down from level L, L becomes a ceiling which can't be reached again
 * for FIO_ADAPT_HOLD_MIN decisions. Each new failure of the same level doubles this hold, up to FIO_ADAPT_HOLD_MAX.
 * Holds are bounded, so that the level still follows conditions which improve.
 *
 * This file has no dependency, and the controller doesn't read any clock :
 * the caller measures time, so the controller can be tested deterministically (tests/adaptTests.c).
 */

#ifndef FILEIO_ADAPT_H
#define FILEIO_ADAPT_H

#define FIO_ADAPT_WINDOW_MIN_MICRO 1000000ULL   /* shortest measurement window : averages input filling a job, then waiting */
#define FIO_ADAPT_WAIT_HIGH_DIVISOR 8           /* waiting for compression during more than 1/8 of the time => faster */
#define FIO_ADAPT_WAIT_LOW_DIVISOR 32           /* waiting for compression during less than 1/32 of the time => stronger */
#define FIO_ADAPT_HOLD_MIN 4                    /* decisions before a failed level can be tried again */
#define FIO_ADAPT_HOLD_MAX 32

typedef enum { FIO_adapt_read = 0, FIO_adapt_wait = 1, FIO_adapt_write = 2 } FIO_adaptActivity_e;

typedef struct {
    unsigned long long activityMicro[3];   /* main thread time spent in each activity, in current window */
    unsigned long long windowMicro;        /* duration of current window */
    unsigned lastJobID;                    /* job ID at last decision */
    unsigned windowJobID;                  /* job ID at the start of current window */
    unsigned settleUntilJobID;             /* no decision until this job is created */
    unsigned nbWorkers;
    int ceiling;                           /* level which proved too slow, not to be reached again for `hold` decisions */
    unsigned hold;
    unsigned holdLength;                   /* hold applied at the last failure of `ceiling` */
    int level;
    int minLevel;
    int maxLevel;
    int decided;                           /* set when last update() evaluated a window, which is kept below */
    unsigned long long lastActivityMicro[3];
    unsigned long long lastWindowMicro;
} FIO_adaptCtx;

static void FIO_adapt_resetWindow(FIO_adaptCtx* ctx)
{
    ctx->activityMicro[FIO_adapt_read] = 0;
    ctx->activityMicro[FIO_adapt_wait] = 0;
    ctx->activityMicro[FIO_adapt_write] = 0;
    ctx->windowMicro = 0;
}

/* FIO_adapt_init() :
 * minLevel and maxLevel are the bounds of adaptation, maxLevel must already be capped to ZSTD_maxCLevel() */
static void FIO_adapt_init(FIO_adaptCtx* ctx, int level, int minLevel, int maxLevel, unsigned nbWorkers)
{
    FIO_adapt_resetWindow(ctx);
    ctx->windowJobID = 0;
    ctx->lastJobID = 0;
    ctx->settleUntilJobID = nbWorkers + 1;   /* warm up : fill all workers first */
    ctx->nbWorkers = nbWorkers;
    ctx->ceiling = maxLevel + 1;
    ctx->hold = 0;
    ctx->holdLength = 0;
    ctx->level = level;
    ctx->minLevel = minLevel;
    ctx->maxLevel = maxLevel;
    ctx->decided = 0;
}

/* FIO_adapt_record() :
 * the main thread spent `micro` microseconds on `activity` */
static void FIO_adapt_record(FIO_adaptCtx* ctx, FIO_adaptActivity_e activity, unsigned long long micro)
{
    ctx->activityMicro[activity] += micro;
}

/* FIO_adapt_waitSteps() :
 * @return : nb of levels to go down, or 0 if compression isn't the bottleneck */
static int FIO_adapt_waitSteps(unsigned long long waitMicro, unsigned long long windowMicro)
{
    if (waitMicro <= windowMicro / FIO_ADAPT_WAIT_HIGH_DIVISOR) return 0;
    /* each decision takes a full job to be applied, which can last many seconds at high levels :
     * when compression is much too slow, take several steps at once */
    return 1 + (waitMicro > windowMicro / 2)
             + (waitMicro > windowMicro / 4 * 3)
             + (waitMicro > windowMicro / 8 * 7);
}

/* FIO_adapt_update() :
 * `elapsedMicro` : time since previous call
 * `currentJobID` : ZSTD_frameProgression.currentJobID, i.e. nb of jobs created so far
 * @return : compression level to use for next jobs */
static int FIO_adapt_update(FIO_adaptCtx* ctx, unsigned long long elapsedMicro, unsigned currentJobID)
{
    int newLevel = ctx->level;
    ctx->windowMicro += elapsedMicro;
    ctx->decided = 0;

    /* a new level can only be applied to a new job */
    if (currentJobID <= ctx->lastJobID) return ctx->level;

    if (currentJobID <= ctx->settleUntilJobID) {
        /* workers still hold jobs started at a previous level : don't measure them */
        FIO_adapt_resetWindow(ctx);
        ctx->windowJobID = currentJobID;
        ctx->lastJobID = currentJobID;
        return ctx->level;
    }

    if (ctx->windowMicro < FIO_ADAPT_WINDOW_MIN_MICRO) return ctx->level;

    {   unsigned long long const waitMicro = ctx->activityMicro[FIO_adapt_wait];
        int const steps = FIO_adapt_waitSteps(waitMicro, ctx->windowMicro);
        if (steps) {
            /* current level is too slow : remember it, and hold it longer if it already failed */
            ctx->holdLength = (ctx->ceiling == ctx->level) ? ctx->holdLength * 2 : FIO_ADAPT_HOLD_MIN;
            if (ctx->holdLength > FIO_ADAPT_HOLD_MAX) ctx->holdLength = FIO_ADAPT_HOLD_MAX;
            ctx->ceiling = ctx->level;
            ctx->hold = ctx->holdLength;
            newLevel -= steps;
            if (newLevel < ctx->minLevel) newLevel = ctx->minLevel;
            newLevel -= (newLevel == 0);   /* skip 0, which means "default level" */
        } else if (waitMicro < ctx->windowMicro / FIO_ADAPT_WAIT_LOW_DIVISOR) {
            /* no waiting : only conclusive over a full cycle of workers */
            if (currentJobID - ctx->windowJobID < ctx->nbWorkers) return ctx->level;
            newLevel += 1;
            newLevel += (newLevel == 0);   /* skip 0 */
            if (newLevel > ctx->maxLevel) newLevel = ctx->maxLevel;
            if (newLevel >= ctx->ceiling && ctx->hold) {
                ctx->hold--;   /* this level failed recently : not yet */
                newLevel = ctx->level;
            }
        }
    }

    if (newLevel != ctx->level) ctx->settleUntilJobID = currentJobID + ctx->nbWorkers + 1;
    ctx->level = newLevel;
    ctx->lastJobID = currentJobID;
    ctx->decided = 1;
    ctx->lastActivityMicro[FIO_adapt_read] = ctx->activityMicro[FIO_adapt_read];
    ctx->lastActivityMicro[FIO_adapt_wait] = ctx->activityMicro[FIO_adapt_wait];
    ctx->lastActivityMicro[FIO_adapt_write] = ctx->activityMicro[FIO_adapt_write];
    ctx->lastWindowMicro = ctx->windowMicro;
    FIO_adapt_resetWindow(ctx);
    ctx->windowJobID = currentJobID;
    return newLevel;
}

#endif /* FILEIO_ADAPT_H */
